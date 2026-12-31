import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/recording_diagnostics_logger.dart';

/// Registers tests from acp_client_capability_service_test.dart.
void registerDomainServicesAcpClientCapabilityServiceTests() {
  group('acp_client_capability_service', () {
    group('AcpClientCapabilityService', () {
      late _ServerTransport transport;
      late AcpClient client;
      late _FakeFileSystem files;
      late _FakeTerminalExecutor terminals;
      late AcpPendingRequestRegistry registry;
      late AcpClientCapabilityService service;

      setUp(() {
        transport = _ServerTransport();
        client = AcpClient(AcpJsonRpcConnection(transport: transport));
        files = _FakeFileSystem();
        terminals = _FakeTerminalExecutor();
        registry = AcpPendingRequestRegistry();
        service = AcpClientCapabilityService(
          fileSystem: files,
          terminalExecutor: terminals,
          allowedRoots: const ['/workspace', '/C:/workspace'],
          registry: registry,
          limits: const AcpClientCapabilityLimits(
            maxFileBytes: 16,
            maxWriteBytes: 16,
            maxTerminalOutputBytes: 2048,
            maxTerminals: 2,
          ),
        )..attach(client);
      });

      tearDown(() async {
        await service.close();
        await client.close();
      });

      group('SSH terminal opening', () {
        const limits = AcpClientCapabilityLimits(
          maxTerminals: 1,
          maxTerminalLifetime: Duration(seconds: 30),
        );
        late MockSshSession session;
        late Completer<SSHSession> opening;
        late MockSessionWithChannel channel;

        Future<void> configureSshTerminal() async {
          // Closing inside the fake-async test body would wait on timers that
          // never elapse; let the tearDown (real time) close the setUp instances.
          final setUpService = service;
          final setUpClient = client;
          addTearDown(() async {
            await setUpService.close();
            await setUpClient.close();
          });
          transport = _ServerTransport();
          client = AcpClient(AcpJsonRpcConnection(transport: transport));
          session = MockSshSession();
          opening = Completer<SSHSession>();
          channel = MockSessionWithChannel();
          final exit = Completer<int?>();
          when(() => session.execute(any())).thenAnswer((_) => opening.future);
          when(() => channel.stdout).thenAnswer((_) => const Stream.empty());
          when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
          when(channel.waitForExit).thenAnswer((_) => exit.future);
          // A server that honours signals reports the exit after TERM.
          when(() => channel.kill(SSHSignal.TERM)).thenAnswer((_) {
            if (!exit.isCompleted) exit.complete(null);
          });
          service = AcpClientCapabilityService(
            fileSystem: files,
            terminalExecutor: AcpSshTerminalExecutor(
              () async => session,
              remoteIsWindows: false,
              openTimeout: limits.terminalOpenTimeout,
            ),
            allowedRoots: const ['/workspace'],
            registry: registry,
            limits: limits,
          )..attach(client);
        }

        void createTerminal(String id) => transport.sendRequest(
          id,
          'terminal/create',
          {'sessionId': 'session-1', 'command': 'long-task'},
        );

        for (final arrivesLate in [false, true]) {
          testWidgets(
            'releases the reservation at the open deadline when the channel '
            '${arrivesLate ? 'arrives late and closes it' : 'never opens'}',
            (tester) async {
              await configureSshTerminal();
              createTerminal('stalled');
              await tester.pump();
              await tester.pump(const Duration(seconds: 9));
              expect(transport.responseForOrNull('stalled'), isNull);

              createTerminal('at-capacity');
              await tester.pump();
              expect(transport.responseFor('at-capacity')['error'], {
                'code': -32000,
                'message': 'Too many active terminals',
              });

              await tester.pump(const Duration(seconds: 1));
              expect(transport.responseFor('stalled')['error'], {
                'code': -32000,
                'message': 'Terminal channel opening timed out',
              });

              when(() => session.execute(any()))
                  .thenAnswer((_) async => channel);
              createTerminal('retry');
              await tester.pump();
              expect(transport.responseFor('retry')['result'], isNotNull);
              verify(() => session.execute(any())).called(2);

              if (arrivesLate) {
                final lateChannel = MockSessionWithChannel();
                opening.complete(lateChannel);
                await tester.pump();
                verify(lateChannel.channel.destroy).called(1);
              }
              verifyNever(() => channel.kill(SSHSignal.TERM));
              await tester.pump(limits.maxTerminalLifetime);
              verify(() => channel.kill(SSHSignal.TERM)).called(1);
              await tester.pump(const Duration(seconds: 5));
              verifyNever(() => channel.kill(SSHSignal.KILL));
              verifyNever(channel.channel.destroy);
            },
          );
        }

        testWidgets('installs the lifetime timer after a normal open', (
          tester,
        ) async {
          await configureSshTerminal();
          createTerminal('normal');
          await tester.pump();
          await tester.pump(const Duration(seconds: 5));
          opening.complete(channel);
          await tester.pump();
          expect(transport.responseFor('normal')['result'], isNotNull);

          await tester.pump(
            limits.maxTerminalLifetime - const Duration(seconds: 1),
          );
          verifyNever(() => channel.kill(SSHSignal.TERM));
          await tester.pump(const Duration(seconds: 1));
          verify(() => channel.kill(SSHSignal.TERM)).called(1);
        });

        testWidgets(
          'escalates a kill the server ignores and settles waiters on destroy',
          (tester) async {
            await configureSshTerminal();
            // EOF and signals are both ignored, as by `sleep 600` on a server
            // without signal support.
            when(() => channel.kill(SSHSignal.TERM)).thenAnswer((_) {});
            when(() => session.execute(any())).thenAnswer((_) async => channel);
            createTerminal('ignores');
            await tester.pump();
            final terminalId =
                (transport.responseFor('ignores')['result']!
                        as Map)['terminalId']
                    as String;
            transport
              ..sendRequest('wait', 'terminal/wait_for_exit', {
                'sessionId': 'session-1',
                'terminalId': terminalId,
              })
              ..sendRequest('kill', 'terminal/kill', {
                'sessionId': 'session-1',
                'terminalId': terminalId,
              });
            await tester.pump();
            verify(() => channel.kill(SSHSignal.TERM)).called(1);
            verifyNever(() => channel.kill(SSHSignal.KILL));
            verifyNever(channel.close);

            await tester.pump(const Duration(seconds: 2));
            verify(() => channel.kill(SSHSignal.KILL)).called(1);
            verifyNever(channel.channel.destroy);
            expect(transport.responseForOrNull('kill'), isNull);

            await tester.pump(const Duration(seconds: 2));
            verify(channel.channel.destroy).called(1);
            expect(transport.responseFor('kill')['result'], isNull);
            expect(transport.responseFor('wait')['result'], {
              'exitCode': null,
              'signal': null,
            });
            verifyNever(channel.close);
            // The lifetime timer finds the terminal already settled.
            await tester.pump(limits.maxTerminalLifetime);
            verifyNever(() => channel.kill(SSHSignal.TERM));
          },
        );
      });

      test('advertises only configured capabilities', () {
        expect(service.capabilities.fileSystem?.readTextFile, isTrue);
        expect(service.capabilities.fileSystem?.writeTextFile, isTrue);
        expect(service.capabilities.terminal, isTrue);
        expect(
          AcpClientCapabilityService(
            fileSystem: null,
            terminalExecutor: null,
            allowedRoots: const [],
            registry: AcpPendingRequestRegistry(),
          ).capabilities.toJson(),
          {
            '_meta': {
              'steering': {'supported': true},
              'subagent-transcript': true,
              'terminal-auth': true,
              'terminal_output': true,
              'x.ai/incrementalBashOutput': true,
              'org.a2ui/ui': {},
              'io.modelcontextprotocol/ui': {
                'mimeTypes': ['text/html;profile=mcp-app'],
              },
            },
            'terminal': false,
            'plan': {},
            'subagents': {},
            'session': {
              'notices': {},
              'compaction': {},
              'promptSuggestions': {},
              'cursors': {},
              'rewind': {},
              'configOptions': {'boolean': {}},
            },
            'auth': {'terminal': true},
            'elicitation': {'form': {}, 'url': {}},
          },
        );
      });

      test('retains permissions and answers with exact option IDs', () async {
        transport.sendRequest('permission-1', 'session/request_permission', {
          'sessionId': 'session-1',
          'toolCall': {'toolCallId': 'call-1'},
          'options': [
            {'optionId': 'agent-option', 'name': 'Allow', 'kind': 'allow_once'},
          ],
        });
        await _settle();

        expect(registry.requests, hasLength(1));
        await service.selectPermission('s:permission-1', 'agent-option');

        expect(transport.responseFor('permission-1')['result'], {
          'outcome': {'outcome': 'selected', 'optionId': 'agent-option'},
        });
        expect(registry.requests, isEmpty);
      });

      test(
        'invalid permission selections leave the request retryable',
        () async {
          transport.sendRequest('permission-1', 'session/request_permission', {
            'sessionId': 'session-1',
            'toolCall': {'toolCallId': 'call-1'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          });
          await _settle();
          final pending = registry.requests.single;

          await expectLater(
            service.selectPermission('s:permission-1', 'unknown'),
            throwsArgumentError,
          );
          expect(registry.requests.single, same(pending));
          expect(transport.responseForOrNull('permission-1'), isNull);
          await service.selectPermission('s:permission-1', 'allow');
          expect(transport.responseFor('permission-1')['result'], {
            'outcome': {'outcome': 'selected', 'optionId': 'allow'},
          });
          expect(registry.requests, isEmpty);
        },
      );

      for (final change in ['session', 'tool', 'option', 'method']) {
        test(
          'rejects a replay that changes the $change without rebinding',
          () async {
            final params = <String, Object?>{
              'sessionId': 'session-1',
              'toolCall': {'toolCallId': 'call-1'},
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
              ],
            };
            transport.sendRequest(
              'replayed',
              'session/request_permission',
              params,
            );
            await _settle();
            final original = registry.requests.single;
            final originalResponder = original.request;
            await service.detach();
            final replayTransport = _ServerTransport();
            final replayClient = AcpClient(
              AcpJsonRpcConnection(transport: replayTransport),
            );
            addTearDown(replayClient.close);
            service.attach(replayClient);
            final changed = <String, Object?>{
              ...params,
              if (change == 'session') 'sessionId': 'session-2',
              if (change == 'tool')
                'toolCall': {'toolCallId': 'different-call'},
              if (change == 'option')
                'options': [
                  {
                    'optionId': 'allow',
                    'name': 'Allow',
                    'kind': 'allow_always',
                  },
                ],
            };
            replayTransport.sendRequest(
              'replayed',
              change == 'method'
                  ? 'fs/write_text_file'
                  : 'session/request_permission',
              change == 'method'
                  ? {
                      'sessionId': 'session-1',
                      'path': '/workspace/a',
                      'content': 'x',
                    }
                  : changed,
            );
            await _settle();

            expect(replayTransport.responseFor('replayed')['error'], {
              'code': -32000,
              'message':
                  'Pending request ID was reused with different parameters',
            });
            expect(registry.requests.single, same(original));
            expect(original.request, same(originalResponder));
            await service.selectPermission('s:replayed', 'allow');
            expect(transport.responseFor('replayed')['result'], isNotNull);
            expect(files.writePaths, isEmpty);
          },
        );
      }

      for (final change in ['sessionId', 'path', 'content']) {
        test('rejects a write replay that changes $change', () async {
          final params = <String, Object?>{
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'edited',
          };
          transport.sendRequest('write-1', 'fs/write_text_file', params);
          await _settle();
          final original = registry.requests.single;
          final originalResponder = original.request;
          await service.detach();
          final replayTransport = _ServerTransport();
          final replayClient = AcpClient(
            AcpJsonRpcConnection(transport: replayTransport),
          );
          addTearDown(replayClient.close);
          service.attach(replayClient);
          replayTransport.sendRequest('write-1', 'fs/write_text_file', {
            ...params,
            change: change == 'path' ? '/workspace/b.txt' : 'different',
          });
          await _settle();

          expect(replayTransport.responseFor('write-1')['error'], isNotNull);
          expect(registry.requests.single, same(original));
          expect(original.request, same(originalResponder));
          expect(service.pendingWriteContent('s:write-1'), 'edited');
          await service.approveWrite('s:write-1');
          expect(files.writePaths, ['/workspace/a.txt']);
          expect(utf8.decode(files.files['/workspace/a.txt']!), 'edited');
          expect(transport.responseFor('write-1')['result'], isNull);
        });
      }

      group('a write whose connection is lost', () {
        const path = '/workspace/a.txt';
        late Completer<void> gate;
        late Future<void> outcome;

        void ask() => transport.sendRequest('write-1', 'fs/write_text_file', {
          'sessionId': 'session-1',
          'path': path,
          'content': 'edited',
        });

        void reconnect() {
          transport = _ServerTransport();
          client = AcpClient(AcpJsonRpcConnection(transport: transport));
          service
            ..attach(client)
            ..takeOverWaitingRequests();
        }

        /// Approves a write, and closes the connection while [step] of it runs.
        Future<void> loseDuring(
          void Function(Future<void> gate) step, {
          Exception failure = const AcpConnectionClosedException(),
        }) async {
          ask();
          await _settle();
          gate = Completer<void>();
          step(gate.future);
          outcome = expectLater(
            service.approveWrite('s:write-1'),
            throwsA(
              isA<Exception>().having(
                (error) => error.runtimeType,
                'type',
                failure.runtimeType,
              ),
            ),
          );
          await _settle();
          await service.detach();
          await client.close();
          gate.complete();
          await outcome;
          expect(registry.requests, hasLength(1));
          // Nor is the host asked for anything until the return.
          files.canonicalizeGate = Future<void>.error(StateError('no host'))
            ..ignore();
          await expectLater(
            service.approveWrite('s:write-1'),
            throwsA(isA<AcpConnectionClosedException>()),
          );
          files.canonicalizeGate = null;
          reconnect();
        }

        test('while its path is checked is made after the return', () async {
          await loseDuring((gate) => files.canonicalizeGate = gate);
          expect(files.writePaths, isEmpty);
          await service.approveWrite('s:write-1');
          expect(files.writePaths, [path]);
          expect(transport.responseFor('write-1'), isNot(contains('error')));
        });

        for (final approved in [true, false]) {
          Future<void> answer() => approved
              ? service.approveWrite('s:write-1')
              : service.rejectWrite('s:write-1');

          test('while the file is written is made once and reported, '
              'approved again: $approved', () async {
            await loseDuring((gate) => files.writeGate = gate);
            // Someone else edits and moves it before the user answers again,
            // and the user no longer allows writes.
            files.files[path] = Uint8List(1);
            files.canonicalWritePaths[path] = '/workspace/b.txt';
            service.setSessionPermissionPolicy(
              'session-1',
              AcpPermissionPolicy.readOnly,
            );
            await answer();
            expect(files.writePaths, [path]);
            expect(files.files[path], hasLength(1));
            expect(transport.responseFor('write-1'), isNot(contains('error')));
            expect(registry.requests, isEmpty);
          });

          test('while the file is written, which fails, is not made again, '
              'approved again: $approved', () async {
            files.writeFailure = const FormatException();
            await loseDuring(
              (gate) => files.writeGate = gate,
              failure: const FormatException(),
            );
            files.writeFailure = null;
            await expectLater(answer(), throwsFormatException);
            expect(files.writePaths, [path]);
            expect(transport.responseFor('write-1')['error'], {
              'code': -32000,
              'message': 'Remote operation failed',
            });
            expect(registry.requests, isEmpty);
          });
        }

        test('and that outlasts its time limit is made once and reported', () {
          final setUpService = service;
          final setUpClient = client;
          fakeAsync((async) {
            transport = _ServerTransport();
            client = AcpClient(AcpJsonRpcConnection(transport: transport));
            service = AcpClientCapabilityService(
              fileSystem: files,
              terminalExecutor: terminals,
              allowedRoots: const ['/workspace'],
              registry: registry,
            )..attach(client);
            ask();
            async.flushMicrotasks();
            gate = Completer<void>();
            files.writeGate = gate.future;
            Object? failure;
            unawaited(
              service
                  .approveWrite('s:write-1')
                  .onError<Object>((error, _) => failure = error),
            );
            async.flushMicrotasks();
            unawaited(client.connection.close());
            async.elapse(const AcpClientCapabilityLimits().fileTimeout);
            expect(failure, isA<TimeoutException>());

            gate.complete();
            async.flushMicrotasks();
            reconnect();
            unawaited(service.approveWrite('s:write-1'));
            async.flushMicrotasks();
            expect(files.writePaths, [path]);
            expect(transport.responseFor('write-1'), isNot(contains('error')));
            expect(registry.requests, isEmpty);
            unawaited(client.connection.close());
            async.flushMicrotasks();
          });
          service = setUpService;
          client = setUpClient;
        });
      });

      test(
        'exact write replay at capacity preserves identity and byte budget',
        () async {
          final params = <String, Object?>{
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'edited',
          };
          await service.close();
          registry = AcpPendingRequestRegistry(
            maxPendingRequests: 1,
            maxPendingContentBytes: utf8.encode(jsonEncode(params)).length,
          );
          service = AcpClientCapabilityService(
            fileSystem: files,
            terminalExecutor: null,
            allowedRoots: const ['/workspace'],
            registry: registry,
          )..attach(client);
          transport.sendRequest('write-1', 'fs/write_text_file', params);
          await _settle();
          final original = registry.requests.single;
          await service.detach();
          final replayTransport = _ServerTransport();
          final replayClient = AcpClient(
            AcpJsonRpcConnection(transport: replayTransport),
          );
          addTearDown(replayClient.close);
          service.attach(replayClient);
          replayTransport.sendRequest('write-1', 'fs/write_text_file', params);
          await _settle();
          expect(registry.requests.single, same(original));
          expect(replayTransport.responseForOrNull('write-1'), isNull);
          await service.approveWrite('s:write-1');
          expect(replayTransport.responseFor('write-1')['result'], isNull);
          expect(transport.responseForOrNull('write-1'), isNull);
          expect(registry.requests, isEmpty);

          replayTransport.sendRequest('write-2', 'fs/write_text_file', params);
          await _settle();
          expect(registry.requests.single.id, 's:write-2');
          await service.rejectWrite('s:write-2');
        },
      );

      test('keeps numeric and string JSON-RPC request IDs distinct', () async {
        Map<String, Object?> permission(String toolCallId) => {
          'sessionId': 'session-1',
          'toolCall': {'toolCallId': toolCallId},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          ],
        };

        transport
          ..sendRequest(1, 'session/request_permission', permission('numeric'))
          ..sendRequest(
            '1',
            'session/request_permission',
            permission('string'),
          );
        await _settle();

        expect(registry.requests.map((request) => request.id).toSet(), {
          'n:1',
          's:1',
        });
        await service.selectPermission('n:1', 'allow');
        await service.selectPermission('s:1', 'allow');

        expect(transport.responseFor(1)['result'], isNotNull);
        expect(transport.responseFor('1')['result'], isNotNull);
        expect(registry.requests, isEmpty);
      });

      test(
        'native YOLO auto-approves allow-once permissions and validated writes',
        () async {
          await service.close();
          registry = AcpPendingRequestRegistry();
          service = AcpClientCapabilityService(
            fileSystem: files,
            terminalExecutor: terminals,
            allowedRoots: const ['/workspace'],
            registry: registry,
            autoApprovePermissions: true,
            limits: const AcpClientCapabilityLimits(maxWriteBytes: 16),
          )..attach(client);

          transport
            ..sendRequest('permission-yolo', 'session/request_permission', {
              'sessionId': 'session-1',
              'toolCall': {'toolCallId': 'call-1'},
              'options': [
                {
                  'optionId': 'persist',
                  'name': 'Always allow',
                  'kind': 'allow_always',
                },
                {
                  'optionId': 'once',
                  'name': 'Allow once',
                  'kind': 'allow_once',
                },
              ],
            })
            ..sendRequest('write-yolo', 'fs/write_text_file', {
              'sessionId': 'session-1',
              'path': '/workspace/a.txt',
              'content': 'edited',
            });
          await _settle();

          expect(transport.responseFor('permission-yolo')['result'], {
            'outcome': {'outcome': 'selected', 'optionId': 'once'},
          });
          expect(transport.responseFor('write-yolo')['result'], isNull);
          expect(utf8.decode(files.files['/workspace/a.txt']!), 'edited');
          expect(registry.requests, isEmpty);
        },
      );

      test(
        'runtime YOLO overrides stay scoped to one shared session',
        () async {
          service.setSessionAutoApprovePermissions('session-1', enabled: true);
          transport
            ..sendRequest('permission-yolo-1', 'session/request_permission', {
              'sessionId': 'session-1',
              'toolCall': {'toolCallId': 'call-1'},
              'options': [
                {
                  'optionId': 'once-1',
                  'name': 'Allow once',
                  'kind': 'allow_once',
                },
              ],
            })
            ..sendRequest('permission-ask-2', 'session/request_permission', {
              'sessionId': 'session-2',
              'toolCall': {'toolCallId': 'call-2'},
              'options': [
                {
                  'optionId': 'once-2',
                  'name': 'Allow once',
                  'kind': 'allow_once',
                },
              ],
            });
          await _settle();

          expect(transport.responseFor('permission-yolo-1')['result'], {
            'outcome': {'outcome': 'selected', 'optionId': 'once-1'},
          });
          expect(registry.requests.map((request) => request.sessionId), [
            'session-2',
          ]);

          service.setSessionAutoApprovePermissions('session-1', enabled: false);
          transport.sendRequest(
            'permission-ask-1',
            'session/request_permission',
            {
              'sessionId': 'session-1',
              'toolCall': {'toolCallId': 'call-3'},
              'options': [
                {
                  'optionId': 'once-3',
                  'name': 'Allow once',
                  'kind': 'allow_once',
                },
              ],
            },
          );
          await _settle();
          expect(
            registry.requests.map((request) => request.sessionId).toSet(),
            {'session-1', 'session-2'},
          );
        },
      );

      test(
        'preserves a pending permission over detach and reconnect replay',
        () async {
          transport.sendRequest('permission-1', 'session/request_permission', {
            'sessionId': 'session-1',
            'toolCall': {'toolCallId': 'call-1'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          });
          await _settle();
          final pending = registry.requests.single;
          final requestedAt = pending.requestedAt;
          await service.detach();
          expect(registry.requests, hasLength(1));

          final reconnectTransport = _ServerTransport();
          final reconnectClient = AcpClient(
            AcpJsonRpcConnection(transport: reconnectTransport),
          );
          service.attach(reconnectClient);
          reconnectTransport.sendRequest(
            'permission-1',
            'session/request_permission',
            {
              // Object key order is not part of replay identity.
              'options': [
                {'kind': 'allow_once', 'name': 'Allow', 'optionId': 'allow'},
              ],
              'toolCall': {'toolCallId': 'call-1'},
              'sessionId': 'session-1',
            },
          );
          await _settle();
          expect(registry.requests.single, same(pending));
          expect(pending.requestedAt, requestedAt);

          await service.selectPermission('s:permission-1', 'allow');
          expect(
            reconnectTransport.responseFor('permission-1')['result'],
            isNotNull,
          );
          await reconnectClient.close();
        },
      );

      test(
        'closeSession cancels only the pending requests for that session, '
        'leaving another session sharing the same registry untouched',
        () async {
          transport
            ..sendRequest('permission-1', 'session/request_permission', {
              'sessionId': 'session-1',
              'toolCall': {'toolCallId': 'call-1'},
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
              ],
            })
            ..sendRequest('permission-2', 'session/request_permission', {
              'sessionId': 'session-2',
              'toolCall': {'toolCallId': 'call-2'},
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
              ],
            });
          await _settle();
          expect(registry.requests, hasLength(2));

          await service.closeSession('session-1');

          // session-1's request was cancelled and removed...
          expect(transport.responseFor('permission-1')['result'], {
            'outcome': {'outcome': 'cancelled'},
          });
          // ...but session-2's is untouched: no response yet, still pending.
          expect(transport.responseForOrNull('permission-2'), isNull);
          expect(registry.requests, hasLength(1));
          expect(registry.requests.single.sessionId, 'session-2');
        },
      );

      test('returns method not found for unknown server methods', () async {
        transport.sendRequest('unknown-1', 'terminal/not_a_method', {});
        await _settle();

        expect(transport.responseFor('unknown-1')['error'], {
          'code': -32601,
          'message': 'Method not found',
        });
      });

      test('reads UTF-8 text and obeys line selections', () async {
        files.files['/workspace/a.txt'] = Uint8List.fromList(
          utf8.encode('one\ntwo\nthree\n'),
        );
        transport.sendRequest('read-1', 'fs/read_text_file', {
          'sessionId': 'session-1',
          'path': '/workspace/a.txt',
          'line': 2,
          'limit': 1,
        });
        await _settle();

        expect(transport.responseFor('read-1')['result'], {'content': 'two\n'});
      });

      test('reads the whole file when line and limit are null', () async {
        files.files['/workspace/a.txt'] = Uint8List.fromList(
          utf8.encode('one\ntwo\n'),
        );
        transport.sendRequest('read-1', 'fs/read_text_file', {
          'sessionId': 'session-1',
          'path': '/workspace/a.txt',
          'line': null,
          'limit': null,
        });
        await _settle();

        expect(transport.responseFor('read-1')['result'], {
          'content': 'one\ntwo\n',
        });
      });

      test(
        'rechecks a cached child policy after awaiting the root policy',
        () async {
          const path = '/workspace/a.txt';
          files.files[path] = Uint8List.fromList([65]);
          service
            ..setSessionAllowedRoots('root', ['/workspace'])
            ..setSessionAllowedRoots('child', [
              '/workspace',
            ], rootSessionId: 'root');
          void read(String id) => transport.sendRequest(
            id,
            'fs/read_text_file',
            {'sessionId': 'child', 'path': path},
          );
          read('warm');
          await _settle();
          expect(files.readPaths, [path]);
          final gate = Completer<void>();
          files.pathGates['/new'] = gate.future;
          service.setSessionAllowedRoots('root', ['/workspace', '/new']);
          read('pending');
          await _settle();
          expect(files.canonicalizedPaths, contains('/new'));
          service.setSessionAllowedRoots('child', [
            '/workspace/work',
          ], rootSessionId: 'root');
          gate.complete();
          await _settle();
          expect(transport.responseFor('pending')['error'], isNotNull);
          expect(files.readPaths, [path]);
        },
      );

      test('a request replayed before its chat registered its workspace is '
          'checked again, not failed', () async {
        // A new app process attaches to a bridge whose agent is waiting on a
        // write. The request arrives before the chat has set itself up.
        final gate = Completer<void>();
        files.canonicalizeGate = gate.future;
        transport.sendRequest('write-1', 'fs/write_text_file', {
          'sessionId': 'session-1',
          'path': '/workspace/a.txt',
          'content': 'ok',
        });
        await _settle();
        service.setSessionAllowedRoots('session-1', const ['/workspace']);
        gate.complete();
        await _settle();

        expect(transport.responseForOrNull('write-1'), isNull);
        expect(service.pendingWriteContent('s:write-1'), 'ok');
        await service.approveWrite('s:write-1');
        await _settle();
        expect(files.writePaths, ['/workspace/a.txt']);
      });

      test('a request whose path the newly registered workspace leaves out is '
          'refused', () async {
        final gate = Completer<void>();
        files.canonicalizeGate = gate.future;
        transport.sendRequest('write-1', 'fs/write_text_file', {
          'sessionId': 'session-1',
          'path': '/workspace/a.txt',
          'content': 'ok',
        });
        await _settle();
        service.setSessionAllowedRoots('session-1', const ['/elsewhere']);
        gate.complete();
        await _settle();

        expect(transport.responseFor('write-1')['error'], isNotNull);
        expect(registry.requests, isEmpty);
      });

      test('child cancellation invalidates a write still validating and permits a later turn', () async {
        service.setSessionAllowedRoots('child', [
          '/workspace',
        ], rootSessionId: 'root');
        final gate = Completer<void>();
        files.canonicalizeGate = gate.future;
        void submit(String id) => transport.sendRequest(
          id,
          'fs/write_text_file',
          {'sessionId': 'child', 'path': '/workspace/a', 'content': 'ok'},
        );
        submit('before');
        await _settle();
        await service.cancelSessionRequests('child');
        gate.complete();
        await _settle();
        expect(transport.responseFor('before')['error'], isNotNull);
        expect(registry.requests, isEmpty);
        submit('after');
        await _settle();
        expect(registry.requests.single.sessionId, 'child');
      });

      test('each session sharing the bridge keeps its own roots', () async {
        for (final path in [
          '/workspace/a.txt',
          '/docs/a.txt',
          '/other/a.txt',
        ]) {
          files.files[path] = Uint8List.fromList(utf8.encode('ok'));
        }
        service
          ..setSessionAllowedRoots('session-a', const ['/workspace', '/docs'])
          ..setSessionAllowedRoots('session-b', const ['/other']);
        Future<Object?> read(String id, String sessionId, String path) async {
          transport.sendRequest(id, 'fs/read_text_file', {
            'sessionId': sessionId,
            'path': path,
          });
          await _settle();
          final response = transport.responseFor(id);
          return response['result'] ?? (response['error']! as Map)['message'];
        }

        const allowed = {'content': 'ok'};
        expect(await read('a-docs', 'session-a', '/docs/a.txt'), allowed);
        expect(
          await read('a-other', 'session-a', '/other/a.txt'),
          isNot(allowed),
        );
        expect(await read('b-other', 'session-b', '/other/a.txt'), allowed);
        expect(
          await read('b-docs', 'session-b', '/docs/a.txt'),
          isNot(allowed),
        );
        // A session without its own roots yet uses the bridge's launch roots.
        expect(await read('new', 'session-new', '/workspace/a.txt'), allowed);
        expect(
          await read('new-docs', 'session-new', '/docs/a.txt'),
          isNot(allowed),
        );

        await service.closeSession('session-a');
        expect(
          await read('closed', 'session-a', '/docs/a.txt'),
          isNot(allowed),
        );
      });

      test(
        'resolves allowed roots once per session until they change',
        () async {
          files.files['/docs/a.txt'] = Uint8List.fromList(utf8.encode('ok'));
          service.setSessionAllowedRoots('session-a', const [
            '/workspace',
            '/docs',
          ]);
          Future<void> read(String id) async {
            transport.sendRequest(id, 'fs/read_text_file', {
              'sessionId': 'session-a',
              'path': '/docs/a.txt',
            });
            await _settle();
            expect(transport.responseFor(id)['result'], {'content': 'ok'});
          }

          await read('first');
          await read('second');
          expect(
            files.canonicalizedPaths.where((path) => path == '/docs'),
            hasLength(1),
          );

          service.setSessionAllowedRoots('session-a', const ['/docs']);
          await read('third');
          expect(
            files.canonicalizedPaths.where((path) => path == '/docs'),
            hasLength(2),
          );
        },
      );

      test(
        'rejects a read that resolves through an escaping symlink',
        () async {
          files.canonicalPaths['/workspace/link/private.txt'] = '/private.txt';
          transport.sendRequest('read-link', 'fs/read_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/link/private.txt',
          });
          await _settle();

          expect(
            (transport.responseFor('read-link')['error']! as Map)['code'],
            -32000,
          );
          expect(files.readPaths, isEmpty);
        },
      );

      test(
        'rejects relative, traversal, oversize, and non-text file reads',
        () async {
          files.files['/workspace/large.txt'] = Uint8List(17);
          files.files['/workspace/binary.txt'] = Uint8List.fromList([0xff]);
          for (final entry in <(String, String)>[
            ('relative', 'file.txt'),
            ('traversal', '/workspace/../secret.txt'),
            ('large', '/workspace/large.txt'),
            ('binary', '/workspace/binary.txt'),
          ]) {
            transport.sendRequest(entry.$1, 'fs/read_text_file', {
              'sessionId': 'session-1',
              'path': entry.$2,
            });
          }
          await _settle();

          for (final id in ['relative', 'traversal', 'large', 'binary']) {
            expect(
              (transport.responseFor(id)['error']! as Map)['code'],
              -32000,
            );
          }
        },
      );

      test(
        'a queued write uses the workspace in effect when approved',
        () async {
          service
            ..setSessionAllowedRoots('root', ['/workspace'])
            ..setSessionAllowedRoots('child', [
              '/workspace',
            ], rootSessionId: 'root');
          transport.sendRequest('pending', 'fs/write_text_file', {
            'sessionId': 'child',
            'path': '/workspace/a.txt',
            'content': 'ok',
          });
          await _settle();
          service.setSessionAllowedRoots('child', [
            '/workspace/work',
          ], rootSessionId: 'root');
          await expectLater(
            service.approveWrite('s:pending'),
            throwsA(isA<AcpClientCapabilityException>()),
          );
          expect(files.writePaths, isEmpty);
        },
      );

      test(
        'queues writes until explicit approval and enforces byte limits',
        () async {
          transport.sendRequest('write-1', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'edited',
          });
          await _settle();
          expect(transport.responseForOrNull('write-1'), isNull);
          expect(files.files['/workspace/a.txt'], isNull);

          await service.approveWrite('s:write-1');
          expect(utf8.decode(files.files['/workspace/a.txt']!), 'edited');
          expect(transport.responseFor('write-1')['result'], isNull);

          transport.sendRequest('write-too-big', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/b.txt',
            'content': '01234567890123456',
          });
          await _settle();
          expect(
            (transport.responseFor('write-too-big')['error']! as Map)['code'],
            -32000,
          );
        },
      );

      for (final autoApprove in [false, true]) {
        test(
          'creates and truncates empty files with autoApprove=$autoApprove',
          () async {
            service.setSessionAutoApprovePermissions(
              'session-1',
              enabled: autoApprove,
            );
            files.files['/workspace/existing.txt'] = Uint8List.fromList([1]);
            for (final name in ['new', 'existing']) {
              final path = '/workspace/$name.txt';
              transport.sendRequest(name, 'fs/write_text_file', {
                'sessionId': 'session-1',
                'path': path,
                'content': '',
              });
              await _settle();
              if (!autoApprove) {
                expect(transport.responseForOrNull(name), isNull);
                expect(files.writePaths, isNot(contains(path)));
                await service.approveWrite('s:$name');
              }
              expect(transport.responseFor(name), containsPair('result', null));
              expect(files.files[path], isEmpty);
            }
            expect(registry.requests, isEmpty);
          },
        );
      }

      test(
        'rejects a write whose parent resolves through an escaping symlink',
        () async {
          files.canonicalWritePaths['/workspace/link/new.txt'] =
              '/private/new.txt';
          transport.sendRequest('write-link', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/link/new.txt',
            'content': 'edited',
          });
          await _settle();

          expect(
            (transport.responseFor('write-link')['error']! as Map)['code'],
            -32000,
          );
          expect(registry.requests, isEmpty);
        },
      );

      test(
        'write approval reports failures before removing the request',
        () async {
          transport.sendRequest('write-failure', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'edited',
          });
          await _settle();
          files.writeFailure = const FileSystemException('SFTP failed');

          await expectLater(
            () => service.approveWrite('s:write-failure'),
            throwsA(isA<FileSystemException>()),
          );
          expect(transport.responseFor('write-failure')['error'], {
            'code': -32000,
            'message': 'Remote operation failed',
          });
          expect(registry.requests, isEmpty);
        },
      );

      test(
        'write approval reports timeout before removing the request',
        () async {
          transport.sendRequest('write-timeout', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'edited',
          });
          await _settle();
          files.writeFailure = TimeoutException('timed out');

          await expectLater(
            () => service.approveWrite('s:write-timeout'),
            throwsA(isA<TimeoutException>()),
          );
          expect(transport.responseFor('write-timeout')['error'], {
            'code': -32000,
            'message': 'Remote operation timed out',
          });
          expect(registry.requests, isEmpty);
        },
      );

      test(
        'bounds aggregate pending write content and releases the budget',
        () async {
          await service.close();
          registry = AcpPendingRequestRegistry(
            maxPendingContentBytes: utf8
                .encode(
                  jsonEncode({
                    'sessionId': 'session-2',
                    'path': '/workspace/three.txt',
                    'content': 'abcdefghijkl',
                  }),
                )
                .length,
          );
          service = AcpClientCapabilityService(
            fileSystem: files,
            terminalExecutor: terminals,
            allowedRoots: const ['/workspace'],
            registry: registry,
            limits: const AcpClientCapabilityLimits(maxWriteBytes: 16),
          )..attach(client);

          transport.sendRequest('write-budget-1', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/one.txt',
            'content': '123456789012',
          });
          await _settle();
          expect(registry.requests, hasLength(1));

          transport.sendRequest('write-budget-2', 'fs/write_text_file', {
            'sessionId': 'session-2',
            'path': '/workspace/two.txt',
            'content': 'abcdefghijkl',
          });
          await _settle();
          expect(
            (transport.responseFor('write-budget-2')['error']! as Map)['code'],
            -32000,
          );
          expect(registry.requests, hasLength(1));

          await service.closeSession('session-1');
          transport.sendRequest('write-budget-3', 'fs/write_text_file', {
            'sessionId': 'session-2',
            'path': '/workspace/three.txt',
            'content': 'abcdefghijkl',
          });
          await _settle();
          expect(registry.requests, hasLength(1));
          expect(registry.requests.single.id, 's:write-budget-3');
        },
      );

      test(
        'permissions share the retained-content budget and release it',
        () async {
          final params = <String, Object?>{
            'sessionId': 'session-1',
            'toolCall': {'toolCallId': 'call-1', 'title': 'Inspect 🔒'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          };
          await service.close();
          registry = AcpPendingRequestRegistry(
            maxPendingContentBytes: utf8.encode(jsonEncode(params)).length,
          );
          service = AcpClientCapabilityService(
            fileSystem: null,
            terminalExecutor: null,
            allowedRoots: const [],
            registry: registry,
          )..attach(client);

          transport.sendRequest('first', 'session/request_permission', params);
          await _settle();
          expect(registry.requests.single.id, 's:first');
          transport.sendRequest('second', 'session/request_permission', params);
          await _settle();
          expect(registry.requests.single.id, 's:first');
          expect(transport.responseFor('second')['result'], {
            'outcome': {'outcome': 'cancelled'},
          });

          await service.selectPermission('s:first', 'allow');
          transport.sendRequest('third', 'session/request_permission', params);
          await _settle();
          expect(registry.requests.single.id, 's:third');
          expect(transport.responseForOrNull('third'), isNull);
        },
      );

      test(
        'bounds terminal environment, cwd, and final shell command',
        () async {
          final oversized = List.filled(8192, 'x').join();
          final expansionHeavy = List.filled(3000, "'").join();

          transport.sendRequest('create-env-limit', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'env': [
              {'name': 'VALUE', 'value': oversized},
            ],
          });
          await _settle();
          expect(
            (transport.responseFor('create-env-limit')['error']!
                as Map)['code'],
            -32000,
          );

          transport.sendRequest('create-cwd-limit', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'cwd': '/workspace/$oversized',
          });
          await _settle();
          expect(
            (transport.responseFor('create-cwd-limit')['error']!
                as Map)['code'],
            -32000,
          );

          transport.sendRequest('create-encoded-limit', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'args': [expansionHeavy],
          });
          await _settle();
          expect(
            (transport.responseFor('create-encoded-limit')['error']!
                as Map)['code'],
            -32000,
          );
          expect(terminals.commands, isEmpty);
        },
      );

      test(
        'scopes terminals to their owner and releases them on session close',
        () async {
          transport.sendRequest('create-owned', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'long-task',
          });
          await _settle();
          final terminalId =
              (transport.responseFor('create-owned')['result']!
                      as Map)['terminalId']
                  as String;

          transport.sendRequest('cross-session-output', 'terminal/output', {
            'sessionId': 'session-2',
            'terminalId': terminalId,
          });
          await _settle();
          expect(
            (transport.responseFor('cross-session-output')['error']!
                as Map)['code'],
            -32000,
          );

          await service.closeSession('session-1');
          expect(terminals.processes.single.killed, isTrue);
        },
      );

      test(
        'publishes terminal output for display and keeps it after release',
        () async {
          transport.sendRequest('create-display', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'npm',
            'args': ['run', 'test suite'],
          });
          await _settle();
          final terminalId =
              (transport.responseFor('create-display')['result']!
                      as Map)['terminalId']
                  as String;
          final display = service.terminalDisplay('session-1', terminalId);
          expect(service.runningTerminals.single.terminalId, terminalId);
          expect(service.runningTerminals.single.sessionId, 'session-1');
          expect(display.value?.command, "npm run 'test suite'");
          expect(display.value?.output, isEmpty);

          final process = terminals.processes.single
            ..addOutput(utf8.encode('ok 1\n'), utf8.encode('warn\n'));
          // The first chunk is published without waiting out the throttle.
          await _settle();
          expect(display.value?.output, 'ok 1\nwarn\n');
          expect(display.value?.exited, isFalse);

          process.exit(const AcpTerminalExitStatus(exitCode: 3));
          await _settle();
          expect(display.value?.exited, isTrue);
          expect(display.value?.exitCode, 3);
          expect(service.runningTerminals, isEmpty);

          transport.sendRequest('release-display', 'terminal/release', {
            'sessionId': 'session-1',
            'terminalId': terminalId,
          });
          await _settle();
          expect(
            transport.responseFor('release-display'),
            isNot(contains('error')),
          );
          expect(display.value?.released, isTrue);
          expect(display.value?.output, 'ok 1\nwarn\n');
          expect(
            identical(
              service.terminalDisplay('session-1', terminalId),
              display,
            ),
            isTrue,
          );
          // Another session never sees this terminal's output.
          expect(
            service.terminalDisplay('session-2', terminalId).value,
            isNull,
          );
          expect(service.terminalDisplay('session-1', 'unknown').value, isNull);
        },
      );

      test('publishes the first terminal chunk immediately and throttles rapid '
          'follow-up chunks', () async {
        transport.sendRequest('create-fast', 'terminal/create', {
          'sessionId': 'session-1',
          'command': 'echo',
          'args': ['stream'],
        });
        await _settle();
        final terminalId =
            (transport.responseFor('create-fast')['result']!
                    as Map)['terminalId']
                as String;
        final display = service.terminalDisplay('session-1', terminalId);
        final snapshots = <String>[];
        display.addListener(() {
          final value = display.value;
          if (value != null) snapshots.add(value.output);
        });

        final process = terminals.processes.single
          ..addOutput(utf8.encode('first line\n'), utf8.encode('err 1\n'));
        // Leading edge flushes via microtask without waiting for the 50 ms
        // display throttle interval.
        await pumpEventQueue(times: 4);
        expect(display.value?.output, 'first line\nerr 1\n');
        expect(snapshots, ['first line\nerr 1\n']);

        // Subsequent rapid chunks within the throttle window coalesce into
        // one trailing-edge update after ~50 ms.
        process
          ..addOutput(utf8.encode('second '), const <int>[])
          ..addOutput(utf8.encode('line\n'), const <int>[]);
        await pumpEventQueue(times: 4);
        expect(display.value?.output, 'first line\nerr 1\n');

        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(display.value?.output, 'first line\nerr 1\nsecond line\n');
        expect(snapshots, [
          'first line\nerr 1\n',
          'first line\nerr 1\nsecond line\n',
        ]);
      });

      group('session teardown admission', () {
        void sendRequests(String prefix, String sessionId) {
          transport
            ..sendRequest('$prefix-terminal', 'terminal/create', {
              'sessionId': sessionId,
              'command': 'long-task',
            })
            ..sendRequest('$prefix-write', 'fs/write_text_file', {
              'sessionId': sessionId,
              'path': '/workspace/$prefix.txt',
              'content': 'updated',
            })
            ..sendRequest('$prefix-permission', 'session/request_permission', {
              'sessionId': sessionId,
              'toolCall': {'toolCallId': '$prefix-call'},
              'options': [
                {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
              ],
            })
            ..sendRequest('$prefix-read', 'fs/read_text_file', {
              'sessionId': sessionId,
              'path': '/workspace/read.txt',
            });
        }

        void expectRejected(String prefix) {
          for (final kind in ['terminal', 'write', 'permission', 'read']) {
            final response = transport.responseFor('$prefix-$kind');
            expect(response['error'], {
              'code': -32000,
              'message': 'Request was cancelled',
            });
            expect(response.containsKey('result'), isFalse);
          }
          expect(files.files.containsKey('/workspace/$prefix.txt'), isFalse);
          expect(
            registry.requests.where(
              (request) => request.id.startsWith('s:$prefix-'),
            ),
            isEmpty,
          );
        }

        Future<void> expectAllowed(String prefix, String sessionId) async {
          expect(
            transport.responseFor('$prefix-terminal')['result'],
            isNotNull,
          );
          expect(transport.responseFor('$prefix-read')['result'], {
            'content': 'read',
          });
          expect(
            registry.requests
                .where((request) => request.sessionId == sessionId)
                .map((request) => request.id),
            unorderedEquals(['s:$prefix-write', 's:$prefix-permission']),
          );
          await service.approveWrite('s:$prefix-write');
          await service.selectPermission('s:$prefix-permission', 'allow');
          expect(
            utf8.decode(files.files['/workspace/$prefix.txt']!),
            'updated',
          );
          expect(transport.responseFor('$prefix-write')['error'], isNull);
          expect(transport.responseFor('$prefix-permission')['result'], {
            'outcome': {'outcome': 'selected', 'optionId': 'allow'},
          });
        }

        // Pending decisions retain their original response channel after reattach.
        // Gate that channel so cancellation cannot block the live bridge's replies.
        Future<void> gateCancellation(Completer<void> gate) async {
          transport.sendRequest('cancel-gated', 'session/request_permission', {
            'sessionId': 'session-1',
            'toolCall': {'toolCallId': 'cancel-call'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          });
          await _settle();
          expect(registry.requests.single.id, 's:cancel-gated');
          transport
            ..gatedResponseId = 'cancel-gated'
            ..responseGate = gate.future;
          await service.detach();
          final oldClient = client;
          addTearDown(oldClient.close);
          transport = _ServerTransport();
          client = AcpClient(AcpJsonRpcConnection(transport: transport));
          service.attach(client);
        }

        setUp(() {
          files.files['/workspace/read.txt'] = Uint8List.fromList(
            utf8.encode('read'),
          );
        });

        for (final duringCancellation in [false, true]) {
          final stage = duringCancellation
              ? 'registry cancellation'
              : 'terminal release';
          for (final failCleanup in [false, true]) {
            test(
              'rejects new requests during $stage with failure=$failCleanup, '
              'allows siblings and later resume',
              () async {
                final gate = Completer<void>();
                addTearDown(() {
                  if (!gate.isCompleted) gate.complete();
                });
                late Future<void> cleanupStarted;
                if (duringCancellation) {
                  final oldTransport = transport;
                  await gateCancellation(gate);
                  cleanupStarted = oldTransport.gatedResponseStarted.future;
                } else {
                  terminals.stdoutCancelGate = gate.future;
                  transport.sendRequest('owned-terminal', 'terminal/create', {
                    'sessionId': 'session-1',
                    'command': 'long-task',
                  });
                  await _settle();
                  cleanupStarted = terminals
                      .processes
                      .single
                      .stdoutCancellationStarted
                      .future;
                  terminals.stdoutCancelGate = null;
                }

                final failure = StateError('cleanup failed');
                var finished = false;
                final closing = service.closeSession('session-1');
                final checkedClose = expectLater(
                  closing.whenComplete(() => finished = true),
                  failCleanup && !duringCancellation
                      ? throwsA(same(failure))
                      : completes,
                );
                await cleanupStarted;
                expect(finished, isFalse);

                sendRequests('blocked', 'session-1');
                await _settle();
                expectRejected('blocked');
                expect(files.readPaths, isEmpty);
                expect(
                  terminals.commands,
                  hasLength(duringCancellation ? 0 : 1),
                );

                sendRequests('sibling', 'session-2');
                await _settle();
                await expectAllowed('sibling', 'session-2');
                expect(finished, isFalse);
                expect(terminals.processes.last.killed, isFalse);

                if (failCleanup) {
                  gate.completeError(failure);
                } else {
                  gate.complete();
                }
                await checkedClose;
                expect(finished, isTrue);
                expect(registry.requests, isEmpty);

                sendRequests('resumed', 'session-1');
                await _settle();
                await expectAllowed('resumed', 'session-1');
                expect(terminals.processes.last.killed, isFalse);
                expect(files.readPaths, hasLength(2));
                expect(
                  terminals.commands,
                  hasLength(duringCancellation ? 2 : 3),
                );
              },
            );
          }
        }

        for (final releaseFirst in [false, true]) {
          test(
            'overlapping closes keep admission blocked when '
            '${releaseFirst ? 'first' : 'second'} close finishes first',
            () async {
              final releaseGate = Completer<void>();
              final cancellationGate = Completer<void>();
              addTearDown(() {
                if (!releaseGate.isCompleted) releaseGate.complete();
                if (!cancellationGate.isCompleted) cancellationGate.complete();
              });
              terminals.stdoutCancelGate = releaseGate.future;
              transport.sendRequest('owned-terminal', 'terminal/create', {
                'sessionId': 'session-1',
                'command': 'long-task',
              });
              await _settle();
              final process = terminals.processes.single;
              terminals.stdoutCancelGate = null;
              final oldTransport = transport;
              await gateCancellation(cancellationGate);

              final firstClose = service.closeSession('session-1');
              await process.stdoutCancellationStarted.future;
              final secondClose = service.closeSession('session-1');
              await oldTransport.gatedResponseStarted.future;
              if (releaseFirst) {
                releaseGate.complete();
                await firstClose;
              } else {
                cancellationGate.complete();
                await secondClose;
              }

              sendRequests('overlap-blocked', 'session-1');
              sendRequests('sibling', 'session-2');
              await _settle();
              expectRejected('overlap-blocked');
              await expectAllowed('sibling', 'session-2');
              expect(terminals.commands, hasLength(2));
              expect(files.readPaths, hasLength(1));

              if (releaseFirst) {
                cancellationGate.complete();
              } else {
                releaseGate.complete();
              }
              await Future.wait([firstClose, secondClose]);
              sendRequests('resumed', 'session-1');
              await _settle();
              await expectAllowed('resumed', 'session-1');
              expect(terminals.commands, hasLength(3));
            },
          );
        }
      });

      for (final closeAll in [false, true]) {
        final boundary = closeAll ? 'service close' : 'session close';
        test('kills terminal starts that finish after $boundary', () async {
          final gate = Completer<void>();
          terminals.startGate = gate.future;
          transport.sendRequest('late-create', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'long-task',
          });
          await _settle();
          expect(terminals.commands, hasLength(1));

          if (closeAll) {
            await service.close();
          } else {
            await service.closeSession('session-1');
          }
          gate.complete();
          await _settle();

          expect(terminals.processes.single.killed, isTrue);
          expect(transport.responseFor('late-create')['error'], isNotNull);
        });

        for (final duringRead in [false, true]) {
          test('does not return file content after $boundary during '
              '${duringRead ? 'read' : 'path validation'}', () async {
            final gate = Completer<void>();
            files.files['/workspace/read.txt'] = Uint8List.fromList(
              utf8.encode('content'),
            );
            if (duringRead) {
              files.readGate = gate.future;
            } else {
              files.canonicalizeGate = gate.future;
            }
            transport.sendRequest('late-read', 'fs/read_text_file', {
              'sessionId': 'session-1',
              'path': '/workspace/read.txt',
            });
            await _settle();
            expect(files.readPaths, hasLength(duringRead ? 1 : 0));
            if (closeAll) {
              await service.close();
            } else {
              await service.closeSession('session-1');
            }
            gate.complete();
            await _settle();

            expect(files.readPaths, hasLength(duringRead ? 1 : 0));
            final response = transport.responseFor('late-read');
            expect(response['error'], isNotNull);
            expect(response.containsKey('result'), isFalse);
          });
        }

        for (final autoApprove in [false, true]) {
          test(
            'does not revive writes after $boundary with YOLO=$autoApprove',
            () async {
              await service.close();
              registry = AcpPendingRequestRegistry();
              service = AcpClientCapabilityService(
                fileSystem: files,
                terminalExecutor: terminals,
                allowedRoots: const ['/workspace'],
                registry: registry,
                autoApprovePermissions: autoApprove,
              )..attach(client);
              final gate = Completer<void>();
              files.canonicalizeGate = gate.future;
              transport.sendRequest('late-write', 'fs/write_text_file', {
                'sessionId': 'session-1',
                'path': '/workspace/late.txt',
                'content': 'late',
              });
              await _settle();

              if (closeAll) {
                await service.close();
              } else {
                await service.closeSession('session-1');
              }
              gate.complete();
              await _settle();

              expect(files.files, isEmpty);
              expect(registry.requests, isEmpty);
              expect(transport.responseFor('late-write')['error'], isNotNull);
            },
          );
        }
      }

      for (final boundary in ['service', 'session', 'detach', 'sibling']) {
        test('auto-approved write completion respects $boundary teardown', () async {
          final gate = Completer<void>();
          files.writeGate = gate.future;
          service.setSessionAutoApprovePermissions('session-1', enabled: true);
          transport.sendRequest('gated-write', 'fs/write_text_file', {
            'sessionId': 'session-1',
            'path': '/workspace/a.txt',
            'content': 'written',
          });
          await _settle();
          expect(files.writePaths, ['/workspace/a.txt']);
          expect(files.files, isEmpty);

          switch (boundary) {
            case 'service':
              await service.close();
            case 'session':
              await service.closeSession('session-1');
            case 'detach':
              await service.detach();
            case 'sibling':
              await service.closeSession('session-2');
          }
          gate.complete();
          await _settle();

          // Teardown cannot undo an already issued remote write, but a canceled
          // request must not send a success reply after the write finishes.
          expect(utf8.decode(files.files['/workspace/a.txt']!), 'written');
          final response = transport.responseFor('gated-write');
          if (boundary == 'service' || boundary == 'session') {
            expect(response['error'], isNotNull);
            expect(response.containsKey('result'), isFalse);
          } else {
            expect(response['error'], isNull);
            expect(response.containsKey('result'), isTrue);
          }
        });
      }

      test(
        'does not start a terminal after its cwd validation is closed',
        () async {
          final gate = Completer<void>();
          files.canonicalizeGate = gate.future;
          transport.sendRequest('late-cwd', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'long-task',
            'cwd': '/workspace',
          });
          await _settle();
          await service.closeSession('session-1');
          gate.complete();
          await _settle();

          expect(terminals.commands, isEmpty);
          expect(transport.responseFor('late-cwd')['error'], isNotNull);
        },
      );

      test('closing one session preserves sibling terminal starts', () async {
        final gate = Completer<void>();
        terminals.startGate = gate.future;
        for (var index = 1; index <= 2; index++) {
          transport.sendRequest('pending-$index', 'terminal/create', {
            'sessionId': 'session-$index',
            'command': 'long-task',
          });
        }
        await _settle();
        await service.closeSession('session-1');
        gate.complete();
        await _settle();

        expect(terminals.processes[0].killed, isTrue);
        expect(terminals.processes[1].killed, isFalse);
        expect(transport.responseFor('pending-2')['result'], isNotNull);
      });

      test('soft detach preserves pending terminal starts', () async {
        final gate = Completer<void>();
        terminals.startGate = gate.future;
        transport.sendRequest('detached-create', 'terminal/create', {
          'sessionId': 'session-1',
          'command': 'long-task',
        });
        await _settle();
        await service.detach();
        gate.complete();
        await _settle();

        expect(terminals.processes.single.killed, isFalse);
        expect(transport.responseFor('detached-create')['result'], isNotNull);
      });

      test('permanently closed services cannot attach again', () async {
        await service.close();
        expect(() => service.attach(client), throwsStateError);
      });

      test(
        'late request failures tolerate a closed response channel',
        () async {
          final gate = Completer<void>();
          terminals.startGate = gate.future;
          transport.sendRequest('closed-create', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'long-task',
          });
          await _settle();
          await service.close();
          await client.close();
          gate.completeError(StateError('SSH session closed'));
          await _settle();

          expect(terminals.processes, isEmpty);
        },
      );

      test('reserves terminal capacity across concurrent creates', () async {
        final gate = Completer<void>();
        terminals.startGate = gate.future;
        for (var index = 1; index <= 3; index++) {
          transport.sendRequest('create-$index', 'terminal/create', {
            'sessionId': 'session-$index',
            'command': 'task-$index',
          });
        }
        await _settle();

        expect(
          (transport.responseFor('create-3')['error']! as Map)['code'],
          -32000,
        );
        gate.complete();
        await _settle();
        await _settle();
        expect(terminals.processes, hasLength(2));
        expect(transport.responseFor('create-1')['result'], isNotNull);
        expect(transport.responseFor('create-2')['result'], isNotNull);
      });

      test(
        'a new service never reuses an earlier service terminal id',
        () async {
          Future<String> firstTerminalId(
            AcpClientCapabilityService target,
            _ServerTransport targetTransport,
          ) async {
            targetTransport.sendRequest('create', 'terminal/create', {
              'sessionId': 'session-1',
              'command': 'echo',
            });
            await _settle();
            return (targetTransport.responseFor('create')['result']!
                    as Map)['terminalId']
                as String;
          }

          final nextTransport = _ServerTransport();
          final nextClient = AcpClient(
            AcpJsonRpcConnection(transport: nextTransport),
          );
          final next = AcpClientCapabilityService(
            fileSystem: files,
            terminalExecutor: terminals,
            allowedRoots: const ['/workspace'],
            registry: AcpPendingRequestRegistry(),
          )..attach(nextClient);
          addTearDown(() async {
            await next.close();
            await nextClient.close();
          });

          // A tool card restored from the first connection must not show the
          // output of the reconnected service's first terminal.
          final first = await firstTerminalId(service, transport);
          expect(first, isNot(await firstTerminalId(next, nextTransport)));
          // The per-service token carries 128 random bits.
          expect(first, matches(RegExp(r'^acp-terminal-[0-9a-f]{32}-1$')));
        },
      );

      test('creates concurrent terminals, truncates output, waits, kills, and releases', () async {
        transport.sendRequest('create-1', 'terminal/create', {
          'sessionId': 'session-1',
          'command': 'echo',
          'args': ['hello'],
          'cwd': '/workspace',
          'outputByteLimit': 8,
        });
        await _settle();
        final terminalId =
            (transport.responseFor('create-1')['result']! as Map)['terminalId']
                as String;
        final process = terminals.processes.single
          ..addOutput(utf8.encode('1234'), utf8.encode('56789'));
        await _settle();

        transport.sendRequest('output-1', 'terminal/output', {
          'sessionId': 'session-1',
          'terminalId': terminalId,
        });
        await _settle();
        final output = transport.responseFor('output-1')['result']! as Map;
        expect(output['output'], '23456789');
        expect(output['truncated'], isTrue);

        process.exit(const AcpTerminalExitStatus(exitCode: 7));
        transport.sendRequest('wait-1', 'terminal/wait_for_exit', {
          'sessionId': 'session-1',
          'terminalId': terminalId,
        });
        await _settle();
        expect(transport.responseFor('wait-1')['result'], {
          'exitCode': 7,
          'signal': null,
        });

        transport.sendRequest('release-1', 'terminal/release', {
          'sessionId': 'session-1',
          'terminalId': terminalId,
        });
        await _settle();
        expect(transport.responseFor('release-1')['result'], isNull);
        transport.sendRequest('output-released', 'terminal/output', {
          'sessionId': 'session-1',
          'terminalId': terminalId,
        });
        await _settle();
        expect(
          (transport.responseFor('output-released')['error']! as Map)['code'],
          -32000,
        );
      });

      test(
        'retains a valid UTF-8 suffix across truncation and split chunks',
        () async {
          transport.sendRequest('create-utf8', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'outputByteLimit': 4,
          });
          await _settle();
          final terminalId =
              (transport.responseFor('create-utf8')['result']!
                      as Map)['terminalId']
                  as String;
          terminals.processes.single
            ..addStdout(utf8.encode('x€'))
            ..addStdout(utf8.encode('yz'));
          await _settle();

          transport.sendRequest('output-utf8', 'terminal/output', {
            'sessionId': 'session-1',
            'terminalId': terminalId,
          });
          await _settle();
          expect(
            (transport.responseFor('output-utf8')['result']! as Map)['output'],
            'yz',
          );

          transport.sendRequest('create-split', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'outputByteLimit': 4,
          });
          await _settle();
          final splitTerminalId =
              (transport.responseFor('create-split')['result']!
                      as Map)['terminalId']
                  as String;
          terminals.processes.last
            ..addStdout(<int>[0x61, 0x62, 0x63, 0xe2])
            ..addStdout(<int>[0x82])
            ..addStdout(<int>[0xac]);
          await _settle();

          transport.sendRequest('output-split', 'terminal/output', {
            'sessionId': 'session-1',
            'terminalId': splitTerminalId,
          });
          await _settle();
          expect(
            (transport.responseFor('output-split')['result']! as Map)['output'],
            'c€',
          );
        },
      );

      test(
        'buffers many small chunks without retaining more than its cap',
        () async {
          const outputByteLimit = 1024;
          const chunkCount = 50000;
          transport.sendRequest('create-stress', 'terminal/create', {
            'sessionId': 'session-1',
            'command': 'echo',
            'outputByteLimit': outputByteLimit,
          });
          await _settle();
          final terminalId =
              (transport.responseFor('create-stress')['result']!
                      as Map)['terminalId']
                  as String;
          final expected = StringBuffer();
          final process = terminals.processes.single;
          for (var index = 0; index < chunkCount; index += 1) {
            final codeUnit = 65 + index % 26;
            process.addStdout(<int>[codeUnit]);
            expected.writeCharCode(codeUnit);
          }
          await _settle();

          transport.sendRequest('output-stress', 'terminal/output', {
            'sessionId': 'session-1',
            'terminalId': terminalId,
          });
          await _settle();
          final result =
              transport.responseFor('output-stress')['result']! as Map;
          expect(result['truncated'], isTrue);
          expect(
            result['output'],
            expected.toString().substring(chunkCount - outputByteLimit),
          );
        },
      );

      test('kills a live terminal and explicit cleanup cancels unresolved requests', () async {
        transport.sendRequest('create-1', 'terminal/create', {
          'sessionId': 'session-1',
          'command': 'long-task',
        });
        await _settle();
        final terminalId =
            (transport.responseFor('create-1')['result']! as Map)['terminalId']
                as String;
        transport.sendRequest('kill-1', 'terminal/kill', {
          'sessionId': 'session-1',
          'terminalId': terminalId,
        });
        await _settle();
        expect(terminals.processes.single.killed, isTrue);

        transport.sendRequest('permission-1', 'session/request_permission', {
          'sessionId': 'session-1',
          'toolCall': {'toolCallId': 'call-1'},
          'options': [
            {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
          ],
        });
        await _settle();
        await service.close();
        expect(transport.responseFor('permission-1')['result'], {
          'outcome': {'outcome': 'cancelled'},
        });
      });
    });

    test('quotes Windows terminal commands without leaking raw values to diagnostics', () {
      final command = buildAcpRemoteTerminalCommand(
        command: r'C:\tool with spaces.exe',
        arguments: const ['a b'],
        environment: const {'TOKEN': 'secret'},
        cwd: '/C:/workspace',
        windows: true,
      );
      expect(command, startsWith('powershell -NoProfile'));
      expect(command, isNot(contains('secret')));
    });

    test('diagnostics retain only safe ACP request metadata', () async {
      final transport = _ServerTransport();
      final client = AcpClient(AcpJsonRpcConnection(transport: transport));
      final logger = RecordingDiagnosticsLogger();
      final service = AcpClientCapabilityService(
        fileSystem: const _ThrowingFileSystem(),
        terminalExecutor: null,
        allowedRoots: const ['/workspace'],
        registry: AcpPendingRequestRegistry(),
        diagnostics: logger,
      )..attach(client);
      transport.sendRequest('read-1', 'fs/read_text_file', {
        'sessionId': 'session-1',
        'path': '/workspace/private.txt',
      });
      await _settle();

      final warnings = logger.events
          .where((event) => event.level == DiagnosticsLogLevel.warning)
          .map((event) => event.fields)
          .toList();
      expect(warnings.single, containsPair('methodCategory', 'fs'));
      expect(warnings.single.keys, isNot(contains('path')));
      expect(warnings.single.keys, isNot(contains('content')));
      expect(warnings.single.keys, isNot(contains('command')));
      await service.close();
      await client.close();
    });

    test('SFTP writes preserve executable and shared existing modes', () async {
      final executableSharedMode = SftpFileMode(
        groupWrite: false,
        otherWrite: false,
      );
      final sftp = _ModePreservingSftp(executableSharedMode);
      final fileSystem = AcpSftpRemoteFileSystem(() async => sftp);

      await fileSystem.write('/workspace/script', Uint8List.fromList([1]));

      expect(
        sftp.appliedModes.whereType<SftpFileMode>(),
        contains(executableSharedMode),
      );
      expect(sftp.appliedModes.last, executableSharedMode);
    });

    test(
      'SFTP writes replace a file on servers without posix-rename',
      () async {
        const regularFile = SftpFileMode.value((1 << 15) | 0x1A4);
        final sftp = _NoReplaceSftp(regularFile);
        final fileSystem = AcpSftpRemoteFileSystem(() async => sftp);
        final bytes = Uint8List.fromList([1]);

        await fileSystem.write('/workspace/script', bytes);
        expect(sftp.files, {'/workspace/script': 'new'});

        // The old file returns when the new one cannot take its place at all.
        sftp
          ..files['/workspace/script'] = 'old'
          ..refusesNew = true;
        await expectLater(
          fileSystem.write('/workspace/script', bytes),
          throwsA(isA<SftpStatusError>()),
        );
        expect(sftp.files, {'/workspace/script': 'old'});
      },
    );

    test(
      'SFTP rollback preserves a competing write and points to the original',
      () async {
        const regularFile = SftpFileMode.value((1 << 15) | 0x1A4);
        final sftp = _NoReplaceSftp(regularFile)..competingWriter = true;
        await expectLater(
          AcpSftpRemoteFileSystem(() async => sftp)
              .write('/workspace/script', Uint8List.fromList([1])),
          throwsA(
            isA<AcpClientCapabilityException>().having(
              (error) => error.message,
              'recovery hint',
              contains('.orig'),
            ),
          ),
        );
        expect(sftp.files['/workspace/script'], 'other');
        final backup = sftp.files.keys.singleWhere(
          (path) => path.endsWith('.orig'),
        );
        expect(sftp.files, {'/workspace/script': 'other', backup: 'old'});
      },
    );

    for (final before in ['a folder', 'a file']) {
      test('SFTP writes never move a folder aside that was $before', () async {
        const folder = SftpFileMode.value((1 << 14) | 0x1ED);
        final sftp = _NoReplaceSftp(
          before == 'a folder'
              ? folder
              : const SftpFileMode.value((1 << 15) | 0x1A4),
        )..modeAfterUpload = folder;
        await expectLater(
          AcpSftpRemoteFileSystem(() async => sftp)
              .write('/workspace/script', Uint8List.fromList([1])),
          throwsA(isA<SftpStatusError>()),
        );
        expect(sftp.renames, 1);
        expect(sftp.files, {'/workspace/script': 'old'});
      });
    }
  });
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

final class _ServerTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  final messages = <Map<String, Object?>>[];
  String? gatedResponseId;
  Future<void>? responseGate;
  final gatedResponseStarted = Completer<void>();

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  /// Closing a single-subscription controller nobody listened to never
  /// completes, so only await delivery when a listener exists.
  @override
  Future<void> close() {
    final done = _incoming.close();
    return _incoming.hasListener ? done : Future<void>.value();
  }

  void sendRequest(Object id, String method, Object? params) {
    _incoming.add(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params})}\n',
      ),
    );
  }

  @override
  Future<void> write(List<int> bytes) async {
    final message = (jsonDecode(utf8.decode(bytes).trim()) as Map)
        .cast<String, Object?>();
    if (message['id'] == gatedResponseId && responseGate != null) {
      gatedResponseStarted.complete();
      await responseGate;
    }
    messages.add(message);
  }

  Map<String, Object?> responseFor(Object id) =>
      messages.lastWhere((message) => message['id'] == id);

  Map<String, Object?>? responseForOrNull(Object id) {
    for (final message in messages.reversed) {
      if (message['id'] == id) return message;
    }
    return null;
  }
}

final class _FakeFileSystem implements AcpRemoteFileSystem {
  final files = <String, Uint8List>{};
  final canonicalPaths = <String, String>{};
  final canonicalWritePaths = <String, String>{};
  final canonicalizedPaths = <String>[];
  final pathGates = <String, Future<void>>{};
  final readPaths = <String>[];
  Exception? writeFailure;
  Future<void>? canonicalizeGate;
  Future<void>? readGate;
  Future<void>? writeGate;
  final writePaths = <String>[];

  @override
  Future<String> canonicalizeExistingPath(String path) async {
    canonicalizedPaths.add(path);
    if (pathGates[path] case final gate?) await gate;
    if (canonicalizeGate case final gate?) await gate;
    return canonicalPaths[path] ?? path;
  }

  @override
  Future<String> canonicalizeWritePath(String path) async {
    if (canonicalizeGate case final gate?) await gate;
    return canonicalWritePaths[path] ?? canonicalPaths[path] ?? path;
  }

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async {
    readPaths.add(path);
    if (readGate case final gate?) await gate;
    final bytes =
        files[path] ??
        (throw const AcpClientCapabilityException('Missing file'));
    if (bytes.length > maxBytes) {
      throw const AcpLimitExceededException(
        'File exceeds the configured limit',
      );
    }

    return bytes;
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {
    writePaths.add(path);
    if (writeGate case final gate?) await gate;
    final failure = writeFailure;
    if (failure != null) throw failure;
    files[path] = bytes;
  }
}

final class _FakeTerminalExecutor implements AcpTerminalExecutor {
  final processes = <_FakeTerminalProcess>[];
  final commands = <String>[];
  Future<void>? startGate;
  Future<void>? stdoutCancelGate;

  @override
  Future<AcpTerminalProcess> start(String command) async {
    commands.add(command);
    if (startGate case final gate?) await gate;
    final process = _FakeTerminalProcess(stdoutCancelGate: stdoutCancelGate);
    processes.add(process);
    return process;
  }
}

final class _FakeTerminalProcess implements AcpTerminalProcess {
  _FakeTerminalProcess({this.stdoutCancelGate});

  final Future<void>? stdoutCancelGate;
  final stdoutCancellationStarted = Completer<void>();
  late final StreamController<List<int>> _stdout = stdoutCancelGate == null
      ? StreamController<List<int>>.broadcast(sync: true)
      : StreamController<List<int>>(
          sync: true,
          onCancel: () {
            stdoutCancellationStarted.complete();
            return stdoutCancelGate!.whenComplete(() {
              unawaited(_stdout.close());
            });
          },
        );
  final _stderr = StreamController<List<int>>.broadcast(sync: true);
  final _exit = Completer<AcpTerminalExitStatus>();
  bool killed = false;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  Future<void> kill() async {
    killed = true;
    exit(const AcpTerminalExitStatus(signal: 'KILL'));
  }

  void exit(AcpTerminalExitStatus status) {
    if (_exit.isCompleted) return;
    _exit.complete(status);
    // Keep gated stdout open so release() explicitly cancels the subscription,
    // rather than stream completion triggering an automatic cancellation.
    if (stdoutCancelGate == null) unawaited(_stdout.close());
    unawaited(_stderr.close());
  }

  void addStdout(List<int> bytes) => _stdout.add(bytes);

  void addStderr(List<int> bytes) => _stderr.add(bytes);

  void addOutput(List<int> stdout, List<int> stderr) {
    addStdout(stdout);
    addStderr(stderr);
  }

  @override
  Future<AcpTerminalExitStatus> waitForExit() => _exit.future;
}

final class _ThrowingFileSystem implements AcpRemoteFileSystem {
  const _ThrowingFileSystem();

  @override
  Future<String> canonicalizeExistingPath(String path) async => path;

  @override
  Future<String> canonicalizeWritePath(String path) async => path;

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) =>
      throw StateError('unexpected remote failure');

  @override
  Future<void> write(String path, Uint8List bytes) =>
      throw StateError('unexpected remote failure');
}

final class _ModePreservingSftp implements SftpClient {
  _ModePreservingSftp(this._existingMode);

  final SftpFileMode _existingMode;
  final appliedModes = <SftpFileMode?>[];

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (path == '/workspace/script') {
      return SftpFileAttrs(mode: _existingMode);
    }
    // ignore: only_throw_errors
    throw SftpStatusError(SftpStatusCode.noSuchFile, 'not found');
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async => _ModePreservingFile(this);

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) async {
    appliedModes.add(attrs.mode);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> remove(String filename) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Renames only to a free name, as SFTP v3 does without posix-rename.
final class _NoReplaceSftp extends _ModePreservingSftp {
  _NoReplaceSftp(super._existingMode);

  final files = <String, String>{'/workspace/script': 'old'};
  SftpFileMode? modeAfterUpload;
  bool refusesNew = false;
  bool competingWriter = false;
  int renames = 0;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async =>
      files.length > 1 && modeAfterUpload != null
      ? SftpFileAttrs(mode: modeAfterUpload)
      : await super.stat(path, followLink: followLink);

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) {
    files[path] = 'new';
    return super.open(path, mode: mode);
  }

  @override
  Future<void> renameNoReplace(String oldPath, String newPath) =>
      rename(oldPath, newPath);

  @override
  Future<void> rename(String oldPath, String newPath) async {
    renames++;
    if (competingWriter && renames == 3) files[newPath] = 'other';
    if (files.containsKey(newPath) || (refusesNew && files[oldPath] == 'new')) {
      // ignore: only_throw_errors
      throw SftpStatusError(SftpStatusCode.failure, 'Failure');
    }
    files[newPath] = files.remove(oldPath)!;
  }

  @override
  Future<void> remove(String filename) async => files.remove(filename);
}

final class _ModePreservingFile implements SftpFile {
  _ModePreservingFile(this._sftp);

  final _ModePreservingSftp _sftp;
  var _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> setStat(SftpFileAttrs attrs) async {
    _sftp.appliedModes.add(attrs.mode);
  }

  @override
  Future<void> close() async {
    _closed = true;
  }

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = 16 * 1024,
    int maxPendingRequests = 64,
  }) async {}

  @override
  SftpFileWriter write(
    Stream<Uint8List> data, {
    int offset = 0,
    void Function(int bytesWritten)? onProgress,
    int chunkSize = 16 * 1024,
    int maxPendingRequests = 64,
  }) => SftpFileWriter(this, data, offset, onProgress);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
