// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_executable_probe.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

MonkeyMuxAcpBridgeService _unusedBridgeService() => MonkeyMuxAcpBridgeService(
  installer: MonkeyMuxInstallerService(
    manifestFuture: Future.value(
      const MonkeyMuxManifest(version: 'test', entries: []),
    ),
    remoteFileService: const RemoteFileService(),
  ),
);

/// Registers tests from acp_bridge_connector_test.dart.
void registerDomainServicesAcpBridgeConnectorTests() {
  group('acp_bridge_connector', () {
    test(
      'side chat quotes the approved launch and releases its SSH channel',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        final session = SshSession(
          connectionId: 42,
          hostId: 42,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        final commands = <String>[];
        final channel = MockSessionWithChannel();
        final done = Completer<void>();
        final stdout = StreamController<Uint8List>();
        when(() => channel.stdout).thenAnswer((_) => stdout.stream);
        when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
        when(() => channel.done).thenAnswer((_) => done.future);
        when(channel.close).thenAnswer((_) => done.complete());
        when(
          () => client.execute(
            any(),
            pty: any(named: 'pty'),
            cancelled: any(named: 'cancelled'),
          ),
        ).thenAnswer((call) async {
          commands.add(call.positionalArguments.single as String);
          return channel;
        });
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (_) async => session,
        );
        final main = MockSessionWithChannel();
        final mainDone = Completer<void>();
        when(() => main.done).thenAnswer((_) => mainDone.future);
        await openNativeChatSshChannel(42, () async => main);
        addTearDown(mainDone.complete);
        final side = await connector.openSideChatClient(
          hostId: 42,
          providerId: 'custom:agent',
          launchArgv: const ['agent', 'acp', 'two words'],
          cwd: '/my project',
          cancelled: () => false,
        );
        final command = decodeMonkeyMuxLoginShellSafeCommand(commands.single)
            .last;
        expect(command, contains("cd -- '/my project'"));
        expect(command, endsWith("exec 'agent' 'acp' 'two words'"));
        final probe = session.runQueuedExec(() async => 'ready');
        await pumpEventQueue();
        expect(pendingQueuedSshExecCountForTesting(42), 0);
        expect(await probe, 'ready');
        await side.close();
        await stdout.close();
        verify(channel.close).called(1);
        verify(channel.channel.destroy).called(1);
      },
    );

    test('a verified side adapter needs no discovery slot after its path cache expires', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      final session = SshSession(
        connectionId: 49,
        hostId: 49,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );
      for (var i = 0; i < 2; i++) {
        final attachment = MockSessionWithChannel();
        final end = Completer<void>();
        when(() => attachment.done).thenAnswer((_) => end.future);
        await openNativeChatSshChannel(49, () async => attachment);
        addTearDown(end.complete);
      }
      // Only the support verification is cached. Discovery would need a
      // command slot that neither open attachment can yield.
      markBuiltinAcpSupportVerified(
        session,
        acpAntigravityProvider,
        '/bin/agy',
      );
      final channel = MockSessionWithChannel();
      final done = Completer<void>();
      final stdout = StreamController<Uint8List>();
      when(() => channel.stdout).thenAnswer((_) => stdout.stream);
      when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
      when(() => channel.done).thenAnswer((_) => done.future);
      when(channel.close).thenAnswer((_) => done.complete());
      when(
        () => client.execute(
          any(),
          pty: any(named: 'pty'),
          cancelled: any(named: 'cancelled'),
        ),
      ).thenAnswer((_) async => channel);
      final connector = MonkeyMuxAcpBridgeConnector(
        bridgeService: _unusedBridgeService(),
        sessionResolver: (_) async => session,
      );
      final side = await connector.openSideChatClient(
        hostId: 49,
        providerId: acpAntigravityProvider.id,
        launchArgv: const ['/bin/agy', 'acp'],
        cwd: '/repo',
        cancelled: () => false,
      );
      expect(pendingQueuedSshExecCountForTesting(49), 0);
      await side.close();
      await stdout.close();
      verify(channel.channel.destroy).called(1);
    });

    test('project launches never fall back to a sibling connection', () async {
      final sibling = MockSshSession();
      when(() => sibling.connectionId).thenReturn(11);
      when(() => sibling.hostId).thenReturn(42);
      final requested = <int>[];
      final connector = MonkeyMuxAcpBridgeConnector(
        bridgeService: _unusedBridgeService(),
        sessionResolver: (_) async => sibling,
        connectionSessionResolver: (id) async {
          requested.add(id);
          return sibling;
        },
      );
      await expectLater(
        connector.startBridge(
          hostId: 42,
          origin: (
            connectionId: 22,
            backend: RemoteMuxBackend.monkeyMux,
            workspace: 'api',
            projectIdentity: 'work-id',
          ),
          providerId: AcpBuiltinProviderIds.copilotCli,
          providerLabel: 'Copilot',
          launchArgv: ['copilot', '--acp'],
          cwd: '/repo',
        ),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (error) => error.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          ),
        ),
      );
      expect(requested, [22]);
    });

    test(
      'restoring Antigravity rejects an alias without built-in ACP',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        final session = SshSession(
          connectionId: 42,
          hostId: 42,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              final command = call.positionalArguments.single as String;
              commands.add(command);
              final output = command.contains('--help')
                  ? '  login    Sign in'
                  : 'antigravity-cli\u001f/opt/bin/antigravity-cli\n';
              final channel = MockSSHSession();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream.value(Uint8List.fromList(utf8.encode(output))),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              return channel;
            });
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (_) async => session,
        );
        await expectLater(
          connector.startBridge(
            hostId: 42,
            providerId: AcpBuiltinProviderIds.antigravity,
            providerLabel: 'Antigravity',
            launchArgv: ['agy', 'acp'],
            cwd: '/repo',
          ),
          throwsA(
            isA<AcpProviderSupportUnavailable>()
                .having((e) => e.provider, 'provider', acpAntigravityProvider)
                .having((e) => e.probeFailed, 'probeFailed', false),
          ),
        );
        expect(commands, hasLength(2));
        expect(commands.last, contains('/opt/bin/antigravity-cli'));
        expect(commands.last, contains('--help'));
      },
    );
    testWidgets(
      'capability binding applies the configured terminal open limit',
      (tester) async {
        final session = MockSshSession();
        final opening = Completer<SSHSession>();
        when(() => session.remoteIsWindows).thenReturn(false);
        when(() => session.execute('task')).thenAnswer((_) => opening.future);
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (_) async => session,
          capabilityLimits: const AcpClientCapabilityLimits(
            terminalOpenTimeout: Duration(seconds: 3),
          ),
        );
        final binding = (await connector.resolveCapabilityBinding(42))!;
        var completed = false;
        final checked = expectLater(
          binding.terminalExecutor
              .start('task')
              .whenComplete(() => completed = true),
          throwsA(
            isA<AcpClientCapabilityException>().having(
              (error) => error.message,
              'message',
              'Terminal channel opening timed out',
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(completed, isFalse);
        await tester.pump(const Duration(seconds: 1));
        expect(completed, isTrue);
        await checked;
      },
    );

    test(
      'capability operations resolve the replacement same-host SSH session',
      () async {
        final first = MockSshSession();
        final second = MockSshSession();
        final sftp = MockSftpClient();
        final firstTerminal = MockSSHSession();
        final secondTerminal = MockSSHSession();
        when(() => first.remoteIsWindows).thenReturn(true);
        when(() => first.execute('first'))
            .thenAnswer((_) async => firstTerminal);
        when(second.sftp).thenAnswer((_) async => sftp);
        when(() => sftp.absolute('/workspace'))
            .thenAnswer((_) async => '/workspace');
        when(() => second.execute('second'))
            .thenAnswer((_) async => secondTerminal);
        var activeSession = first;
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (hostId) async {
            expect(hostId, 42);
            return activeSession;
          },
        );
        final binding = (await connector.resolveCapabilityBinding(42))!;
        final existing = await binding.terminalExecutor.start('first');

        activeSession = second;
        expect(
          await binding.fileSystem.canonicalizeExistingPath('/workspace'),
          '/workspace',
        );
        final replacement = await binding.terminalExecutor.start('second');
        for (final terminal in [firstTerminal, secondTerminal]) {
          when(terminal.waitForExit).thenAnswer((_) async => null);
        }
        await existing.kill();
        await replacement.kill();

        verifyNever(first.sftp);
        verify(() => second.execute('second')).called(1);
        verify(() => firstTerminal.kill(SSHSignal.TERM)).called(1);
        verify(() => secondTerminal.kill(SSHSignal.TERM)).called(1);
      },
    );

    for (final (home, expected) in [
      ('/Users/demo', '/Users/demo/Code/project'),
      ('/C:/Users/demo', r'C:\Users\demo\Code\project'),
    ]) {
      test('canonicalizes tilde cwd under $home to native syntax', () async {
        final sftp = MockSftpClient();
        final session = MockSshSession();
        when(session.sftp).thenAnswer((_) async => sftp);
        when(() => session.remoteIsWindows).thenReturn(false);
        when(() => sftp.absolute('.')).thenAnswer((_) async => home);
        when(() => sftp.absolute('$home/Code/project'))
            .thenAnswer((_) async => '$home/Code/project');
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (_) async => session,
        );
        expect(
          await connector.resolveWorkingDirectory(1, '~/Code/project'),
          expected,
        );
      });
    }

    test('asks the host once for each folder', () async {
      final asked = <String>[];
      MockSshSession connection(String home) {
        final sftp = MockSftpClient();
        final session = MockSshSession();
        when(session.sftp).thenAnswer((_) async => sftp);
        when(() => session.remoteIsWindows).thenReturn(false);
        when(() => sftp.absolute(any())).thenAnswer((call) async {
          final path = call.positionalArguments.single as String;
          asked.add(path);
          return switch (path) {
            '.' => home,
            '/work/link' => '/work/target',
            _ => path,
          };
        });
        return session;
      }

      var session = connection('/home/dev');
      final connector = MonkeyMuxAcpBridgeConnector(
        bridgeService: _unusedBridgeService(),
        sessionResolver: (_) async => session,
      );
      Future<(String, List<String>)> resolve(String cwd) async {
        asked.clear();
        final path = await connector.resolveWorkingDirectory(1, cwd);
        return (path, asked.toList());
      }

      Matcher finds(String path, List<String> asked) =>
          isA<(String, List<String>)>()
              .having((result) => result.$1, 'path', path)
              .having((result) => result.$2, 'asked', asked);

      // Every launch resolves links again: they can change at any time.
      expect(
        await resolve('/work/link'),
        finds('/work/target', ['/work/link']),
      );
      expect(
        await resolve('/work/link'),
        finds('/work/target', ['/work/link']),
      );
      expect(await resolve('~'), finds('/home/dev', ['.']));
      expect(await resolve('~'), finds('/home/dev', []));
      expect(await resolve('~/app'), finds('/home/dev/app', ['/home/dev/app']));
      expect(await resolve('app'), finds('/home/dev/app', ['/home/dev/app']));

      // Another connection of the host can belong to another user.
      session = connection('/home/ops');
      expect(
        await resolve('~/app'),
        finds('/home/ops/app', ['.', '/home/ops/app']),
      );
    });

    test(
      'trusts a stored absolute cwd on reconnect without opening SFTP',
      () async {
        var resolvedSession = false;
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: _unusedBridgeService(),
          sessionResolver: (_) async {
            resolvedSession = true;
            throw StateError('SFTP should not be needed');
          },
        );

        final resolved = await connector.resolveWorkingDirectory(
          1,
          '/Users/demo/Code/project',
          trustAbsolute: true,
        );

        expect(resolved, '/Users/demo/Code/project');
        expect(resolvedSession, isFalse);
      },
    );

    test(
      'replaceBridge rejects detached workspace without probing executables',
      () async {
        final client = MockSshClient();
        final session =
            SshSession(
                connectionId: 43,
                hostId: 43,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'example.test',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = null;
        final installer = MonkeyMuxInstallerService(
          manifestFuture: Future.value(
            const MonkeyMuxManifest(version: 'test', entries: []),
          ),
          remoteFileService: const RemoteFileService(),
        );
        final monkeyMux = MonkeyMuxService(installer: installer);
        final connector = MonkeyMuxAcpBridgeConnector(
          bridgeService: MonkeyMuxAcpBridgeService(
            installer: installer,
            monkeyMuxService: monkeyMux,
          ),
          sessionResolver: (_) async => session,
          monkeyMux: monkeyMux,
        );

        await expectLater(
          connector.replaceBridge(
            hostId: 43,
            replaceBridgeId: '0123456789abcdef0123456789abcdef',
            providerId: AcpBuiltinProviderIds.openCode,
            providerLabel: 'OpenCode',
            launchArgv: const ['opencode', 'acp'],
            cwd: '/repo',
          ),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (error) => error.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
            ),
          ),
        );

        verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      },
    );
  });
}
