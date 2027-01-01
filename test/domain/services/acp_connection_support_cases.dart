// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/services/acp_executable_probe.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/widgets/acp_connection_support.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

void registerAcpConnectionSupportTests() {
  group('acp_connection_support', () {
    tearDown(resetQueuedSshExecsForTesting);
    for (final windows in [false, true]) {
      for (final executable in ['opencode2', 'opencode', 'open-code']) {
        test(
          'OpenCode sign-in uses cached launch probe: windows=$windows executable=$executable',
          () async {
            final client = MockSshClient();
            when(() => client.remoteVersion).thenReturn(
              windows
                  ? 'SSH-2.0-OpenSSH_for_Windows_9.5'
                  : 'SSH-2.0-OpenSSH_9.6',
            );
            final prefix = windows ? 'C:/tools' : '/opt/tools';
            var probes = 0;
            when(
              () => client.execute(any(), pty: any(named: 'pty')),
            ).thenAnswer((_) async {
              probes++;
              final channel = MockSSHSession();
              final output =
                  '$executable\u001f$prefix/$executable\n'
                  '${executable == 'opencode2' ? 'opencode\u001f$prefix/opencode\n' : ''}';
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(utf8.encode(output)),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
            final session = SshSession(
              connectionId: 92,
              hostId: 3,
              client: client,
              config: const SshConnectionConfig(
                hostname: 'example.test',
                port: 22,
                username: 'dev',
              ),
            );
            await prewarmAcpRemoteExecutables(session);
            final command = await resolveAcpTerminalAuthCommand(
              providerId: AcpBuiltinProviderIds.openCode,
              session: session,
            );
            expect(command?.argv, [executable, 'auth', 'login']);
            expect(probes, 1);
          },
        );
      }
    }
    for (final windows in [false, true]) {
      for (final (installed, native) in [
        (true, true),
        (true, false),
        (false, false),
      ]) {
        testWidgets(
          'Antigravity requires built-in ACP: windows=$windows installed=$installed native=$native',
          (tester) async {
            var failNextProbe = native;
            final executable = windows ? 'antigravity-cli' : 'agy';
            final client = MockSshClient();
            when(() => client.remoteVersion).thenReturn(
              windows
                  ? 'SSH-2.0-OpenSSH_for_Windows_9.5'
                  : 'SSH-2.0-OpenSSH_9.6',
            );
            final prefix = windows ? 'C:/tools' : '/opt/tools';
            when(
              () => client.execute(any(), pty: any(named: 'pty')),
            ).thenAnswer((call) async {
              final command = decodeEncodedPowerShell(
                call.positionalArguments.single as String,
              );
              final help = command.contains('--help');
              if (help && failNextProbe) {
                failNextProbe = false;
                throw TimeoutException('test probe timed out');
              }
              final channel = MockSSHSession();
              Stream<Uint8List> output(String text) =>
                  Stream.value(Uint8List.fromList(utf8.encode(text)));
              when(() => channel.stdout).thenAnswer(
                (_) => output(
                  help
                      ? ''
                      : '${installed ? '$executable\u001f$prefix/$executable\n' : ''}'
                            'npx\u001f$prefix/npx\nagy-acp\u001f$prefix/agy-acp\n'
                            '$acpExecutableProbeCompleteMarker\n',
                ),
              );
              // agy prints its subcommand list to stderr.
              when(() => channel.stderr).thenAnswer(
                (_) => output(
                  help
                      ? 'Available subcommands:\n  help   Show help\n${native ? '  acp    Start the ACP server\n' : ''}'
                      : '',
                ),
              );
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
            final session = SshSession(
              connectionId: 95,
              hostId: 3,
              client: client,
              config: const SshConnectionConfig(
                hostname: 'example.test',
                port: 22,
                username: 'dev',
              ),
            );
            await tester.pumpWidget(
              const MaterialApp(home: Scaffold(body: SizedBox())),
            );
            Future<({AcpLaunchCommand? override, bool terminal})?>
            launchChat() => resolveAcpRemoteProviderLaunch(
              context: tester.element(find.byType(Scaffold)),
              session: session,
              provider: acpAntigravityProvider,
              canUseTerminalCli: true,
              requireAgentManagementAccess: () async => true,
            );
            if (native) {
              final failed = launchChat();
              await tester.pumpAndSettle();
              expect(
                find.textContaining('Could not check Antigravity CLI'),
                findsOneWidget,
              );
              expect(find.text('Install and start'), findsNothing);
              await tester.tap(find.text('Cancel'));
              await tester.pumpAndSettle();
              expect(await failed, isNull);
            }
            final launch = launchChat();
            await tester.pumpAndSettle();
            if (!native) {
              expect(
                find.textContaining('Install or update Antigravity CLI'),
                findsOneWidget,
              );
              // The CLI's official installer is offered, as in Agent
              // Management.
              expect(find.text('Install or update Antigravity?'), findsOne);
              expect(
                find.text(
                  windows
                      ? 'https://antigravity.google/cli/install.ps1'
                      : 'https://antigravity.google/cli',
                ),
                findsOne,
              );
              expect(find.text('Install and start'), findsOne);
              await tester.tap(find.text('Cancel'));
              await tester.pumpAndSettle();
              expect(await launch, isNull);
              return;
            }
            final command = (await launch)!.override!;
            expect(command.argv, ['$prefix/$executable', 'acp']);
            expect(
              isApprovedAcpBuiltinLaunchOverride(
                acpAntigravityProvider,
                command,
              ),
              isTrue,
            );
          },
        );
      }
    }
    for (final (providerId, installed, expectedArgv) in [
      (
        AcpBuiltinProviderIds.copilotCli,
        'github-copilot',
        ['github-copilot', 'login'],
      ),
      (AcpBuiltinProviderIds.copilotCli, 'copilot', ['copilot', 'login']),
      (AcpBuiltinProviderIds.hermes, 'hermes-agent', ['hermes-agent']),
      // A provider whose sign-in executable is not a probe candidate keeps
      // its declared command even when the probe finds nothing.
      (
        AcpBuiltinProviderIds.claudeAgent,
        'claude-agent-acp',
        ['claude', '/login'],
      ),
      // Standard PATH install for Muse uses the clean bare command name.
      (AcpBuiltinProviderIds.museCode, 'muse', ['muse', 'login']),
    ]) {
      test('terminal sign-in substitutes the installed probe candidate: '
          '$providerId installed=$installed', () async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = MockSessionWithChannel();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(
                    utf8.encode('$installed\u001f/opt/tools/$installed\n'),
                  ),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
        final session = SshSession(
          connectionId: 93,
          hostId: 3,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        final command = await resolveAcpTerminalAuthCommand(
          providerId: providerId,
          session: session,
        );
        expect(command?.argv, expectedArgv);
      });
    }
    for (final windows in [false, true]) {
      for (final adapterWasInstalled in [false, true]) {
        for (final installedMuse in [false, true]) {
          testWidgets(
            'Muse launch requires CLI: windows=$windows adapter=$adapterWasInstalled muse=$installedMuse',
            (tester) async {
              var installedAdapter = adapterWasInstalled;
              final installs = <String>[];
              final client = MockSshClient();
              when(() => client.remoteVersion).thenReturn(
                windows
                    ? 'SSH-2.0-OpenSSH_for_Windows_9.5'
                    : 'SSH-2.0-OpenSSH_9.6',
              );
              final prefix = windows ? 'C:/tools' : '/opt/tools';
              when(() => client.execute(any(), pty: any(named: 'pty')))
                  .thenAnswer((invocation) async {
                    final command = decodeEncodedPowerShell(
                      invocation.positionalArguments.single as String,
                    );
                    final channel = MockSSHSession();
                    if (command.contains('npm install -g')) {
                      installs.add(command);
                      installedAdapter = true;
                    }
                    final output = [
                      'npm\u001f$prefix/npm',
                      acpExecutableProbeCompleteMarker,
                      if (installedAdapter)
                        'muse-code-acp\u001f$prefix/muse-code-acp',
                      if (installedMuse) 'muse\u001f$prefix/muse',
                    ].join('\n');
                    when(() => channel.stdout).thenAnswer(
                      (_) => Stream<Uint8List>.value(
                        Uint8List.fromList(utf8.encode(output)),
                      ),
                    );
                    when(() => channel.stderr)
                        .thenAnswer((_) => const Stream<Uint8List>.empty());
                    when(() => channel.done).thenAnswer((_) async {});
                    when(() => channel.exitCode).thenReturn(0);
                    when(channel.close).thenReturn(null);
                    return channel;
                  });
              final session = SshSession(
                connectionId: 1,
                hostId: 1,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'example.test',
                  port: 22,
                  username: 'dev',
                ),
              );
              ({AcpLaunchCommand? override, bool terminal})? result;
              var completed = false;
              await tester.pumpWidget(
                MaterialApp(
                  home: Builder(
                    builder: (context) => Scaffold(
                      body: TextButton(
                        onPressed: () async {
                          result = await resolveAcpRemoteProviderLaunch(
                            context: context,
                            session: session,
                            provider: acpMuseCodeProvider,
                            canUseTerminalCli: true,
                            requireAgentManagementAccess: () async => true,
                          );
                          completed = true;
                        },
                        child: const Text('Launch'),
                      ),
                    ),
                  ),
                ),
              );
              await tester.tap(find.text('Launch'));
              await tester.pumpAndSettle();
              if (!installedMuse) {
                expect(find.text('Muse Code unavailable'), findsOneWidget);
                expect(find.textContaining('Install muse'), findsOneWidget);
                expect(find.text('Install and start'), findsNothing);
                expect(find.text('Use terminal CLI'), findsNothing);
                await tester.tap(find.text('OK'));
                await tester.pumpAndSettle();
                expect(completed, isTrue);
                expect(result, isNull);
              } else {
                if (!adapterWasInstalled) {
                  expect(
                    find.text('Install the Muse Code adapter?'),
                    findsOneWidget,
                  );
                  expect(
                    find.text('npm install -g @bex-co/muse-code-acp@latest'),
                    findsOneWidget,
                  );
                  await tester.tap(find.text('Install and start'));
                  await tester.pumpAndSettle();
                }
                // The install is the command Agent Management runs.
                expect(installs, [
                  if (!adapterWasInstalled)
                    decodeEncodedPowerShell(
                      buildAgentInstallCommand(
                        agentAcpRuntimeDefinitions.singleWhere(
                          (definition) => definition.id == 'acp:muse',
                        ),
                        windows: windows,
                        update: false,
                      )!,
                    ),
                ]);
                expect(completed, isTrue);
                expect(result!.terminal, isFalse);
                expect(result!.override!.argv, ['$prefix/muse-code-acp']);
              }
            },
          );
        }
      }
    }

    for (final windows in [false, true]) {
      for (final (provider, runtimeId, executable, title, summary) in [
        (
          acpClaudeAgentProvider,
          'acp:claude',
          'claude-agent-acp',
          'Install the Claude Code adapter?',
          'npm install -g @agentclientprotocol/claude-agent-acp@latest',
        ),
        (
          acpCopilotCliProvider,
          'cli:copilot',
          'copilot',
          'Install Copilot CLI?',
          windows
              ? 'winget install GitHub.Copilot'
              : 'https://gh.io/copilot-install',
        ),
        (
          acpOpenCodeProvider,
          'cli:opencode',
          'opencode',
          'Install OpenCode?',
          windows
              ? 'npm install -g @opencode/cli@latest'
              : 'https://opencode.ai/v2/install',
        ),
        (
          acpGrokBuildProvider,
          'cli:grok',
          'grok',
          'Install Grok Build?',
          windows
              ? 'https://x.ai/cli/unified/install.ps1'
              : 'https://x.ai/cli/unified/install.sh',
        ),
      ]) {
        testWidgets('a missing provider installs what Agent Management '
            'installs: windows=$windows runtime=$runtimeId', (tester) async {
          final expected = buildAgentInstallCommand(
            agentRuntimeDefinitions.singleWhere(
              (definition) => definition.id == runtimeId,
            ),
            windows: windows,
            update: false,
          )!;
          final client = MockSshClient();
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.6',
          );
          final prefix = windows ? 'C:/tools' : '/opt/tools';
          var installs = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.single as String;
                var stdout = [
                  if (summary.startsWith('npm ')) 'npm\u001f$prefix/npm',
                  acpExecutableProbeCompleteMarker,
                  '',
                ].join('\n');
                if (command == expected) {
                  installs++;
                  stdout = '';
                } else if (installs > 0) {
                  stdout += '$executable\u001f$prefix/$executable\n';
                }
                final channel = MockSSHSession();
                when(() => channel.stdout).thenAnswer(
                  (_) => Stream<Uint8List>.value(
                    Uint8List.fromList(utf8.encode(stdout)),
                  ),
                );
                when(() => channel.stderr)
                    .thenAnswer((_) => const Stream<Uint8List>.empty());
                when(() => channel.done).thenAnswer((_) async {});
                when(() => channel.exitCode).thenReturn(0);
                when(channel.close).thenReturn(null);
                return channel;
              });
          final session = SshSession(
            connectionId: 98,
            hostId: 3,
            client: client,
            config: const SshConnectionConfig(
              hostname: 'example.test',
              port: 22,
              username: 'dev',
            ),
          );
          final results = <({AcpLaunchCommand? override, bool terminal})?>[];
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async => results.add(
                      await resolveAcpRemoteProviderLaunch(
                        context: context,
                        session: session,
                        provider: provider,
                        canUseTerminalCli: true,
                        requireAgentManagementAccess: () async => true,
                      ),
                    ),
                    child: const Text('Launch'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Launch'));
          await tester.pumpAndSettle();
          expect(find.text(title), findsOne);
          expect(find.text(summary), findsOne);
          await tester.tap(find.text('Install and start'));
          await tester.pumpAndSettle();
          expect(installs, 1);
          expect(results.single!.terminal, isFalse);
          expect(results.single!.override!.argv, [
            '$prefix/$executable',
            ...provider.launchCommand.arguments,
          ]);
        });
      }
    }

    testWidgets(
      'missing deprecated Cursor Agent shows deprecation notice and offers no install',
      (tester) async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = MockSSHSession();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(
                    utf8.encode('$acpExecutableProbeCompleteMarker\n'),
                  ),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
        final session = SshSession(
          connectionId: 100,
          hostId: 3,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: SizedBox())),
        );
        final launch = resolveAcpRemoteProviderLaunch(
          context: tester.element(find.byType(Scaffold)),
          session: session,
          provider: acpCursorAgentProvider,
          canUseTerminalCli: true,
          requireAgentManagementAccess: () async => true,
        );
        await tester.pumpAndSettle();
        expect(find.text('Cursor Agent unavailable'), findsOne);
        expect(find.textContaining('Grok Build'), findsOne);
        expect(find.text('Install and start'), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(await launch, isNull);
      },
    );

    testWidgets('the profile picker stays away once the chat is left', (
      tester,
    ) async {
      final reply = Completer<void>();
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            await reply.future;
            final channel = MockSSHSession();
            when(() => channel.stdout).thenAnswer(
              (_) => Stream.value(
                Uint8List.fromList(
                  utf8.encode(
                    '__MONKEYSSH_ACP_PROFILE__\u001fdefault\u001f0\n'
                    '__MONKEYSSH_ACP_PROFILE__\u001fwork\u001f1\n',
                  ),
                ),
              ),
            );
            when(() => channel.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.done).thenAnswer((_) async {});
            when(() => channel.exitCode).thenReturn(0);
            when(channel.close).thenReturn(null);
            return channel;
          });
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      var here = true;
      final profile = selectAcpLaunchProfile(
        context: tester.element(find.byType(Scaffold)),
        session: SshSession(
          connectionId: 98,
          hostId: 3,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        ),
        provider: acpHermesProvider,
        stillWanted: () => here,
      );
      await tester.pump();

      here = false;
      reply.complete();
      await tester.pumpAndSettle();
      expect(find.text('work'), findsNothing);
      expect(await profile, isNull);
    });

    testWidgets('a probe that did not finish offers no install', (
      tester,
    ) async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            // The shell died before the probe printed anything.
            final channel = MockSSHSession();
            when(() => channel.stdout)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.done).thenAnswer((_) async {});
            when(() => channel.exitCode).thenReturn(0);
            when(channel.close).thenReturn(null);
            return channel;
          });
      final session = SshSession(
        connectionId: 99,
        hostId: 3,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      final launch = resolveAcpRemoteProviderLaunch(
        context: tester.element(find.byType(Scaffold)),
        session: session,
        provider: acpCursorAgentProvider,
        canUseTerminalCli: true,
        requireAgentManagementAccess: () async => true,
      );
      await tester.pumpAndSettle();
      expect(find.text('Cursor Agent unavailable'), findsOne);
      expect(
        find.textContaining('Could not check this host for Cursor Agent'),
        findsOne,
      );
      expect(find.text('Install and start'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await launch, isNull);
    });

    for (final (npm, choice, onPath, installExit, pro) in [
      (true, 'Install and start', false, 0, true),
      (true, 'Install and start', true, 1, true),
      (true, 'Install and start', true, 0, false),
      (true, 'Use terminal CLI', true, 0, true),
      (true, 'Cancel', true, 0, true),
      (false, 'Use terminal CLI', true, 0, true),
    ]) {
      testWidgets('Codex adapter dialog: npm=$npm choice=$choice '
          'onPath=$onPath installExit=$installExit pro=$pro', (tester) async {
        var accessChecks = 0;
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        var installs = 0;
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          final command = invocation.positionalArguments.single as String;
          // The install runs npm, so npx alone does not offer it and npm
          // alone does.
          var stdout =
              '${npm ? 'npm\u001f/opt/tools/npm' : 'npx\u001f/opt/tools/npx'}\n'
              '$acpExecutableProbeCompleteMarker\n';
          var stderr = '';
          var exitCode = 0;
          if (command.contains('npm install -g')) {
            installs++;
            exitCode = installExit;
            stdout = '';
            if (exitCode != 0) stderr = 'npm error code EACCES\n';
          } else if (installs > 0 && onPath) {
            stdout += 'codex-acp\u001f/opt/tools/codex-acp\n';
          }
          final channel = MockSSHSession();
          when(() => channel.stdout).thenAnswer(
            (_) => Stream<Uint8List>.value(
              Uint8List.fromList(utf8.encode(stdout)),
            ),
          );
          when(() => channel.stderr).thenAnswer(
            (_) => Stream<Uint8List>.value(
              Uint8List.fromList(utf8.encode(stderr)),
            ),
          );
          when(() => channel.done).thenAnswer((_) async {});
          when(() => channel.exitCode).thenReturn(exitCode);
          when(channel.close).thenReturn(null);
          return channel;
        });
        final session = SshSession(
          connectionId: 97,
          hostId: 3,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        final results = <({AcpLaunchCommand? override, bool terminal})?>[];
        // A narrow phone: the three actions must still fit.
        tester.view
          ..physicalSize = const Size(320, 640)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async => results.add(
                    await resolveAcpRemoteProviderLaunch(
                      context: context,
                      session: session,
                      provider: acpCodexProvider,
                      canUseTerminalCli: true,
                      requireAgentManagementAccess: () async {
                        accessChecks++;
                        return pro;
                      },
                    ),
                  ),
                  child: const Text('Launch'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Launch'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.text(
            npm ? 'Install the Codex adapter?' : 'Codex adapter not installed',
          ),
          findsOneWidget,
        );
        expect(
          find.text('Install and start'),
          npm ? findsOneWidget : findsNothing,
        );
        await tester.tap(find.text(choice));
        await tester.pumpAndSettle();
        // Only an install asks for Agent Management access.
        expect(accessChecks, choice == 'Install and start' ? 1 : 0);
        if (!pro) {
          // Without Pro nothing is installed and the dialog is back, with
          // the terminal CLI still on offer.
          expect(installs, 0);
          expect(results, isEmpty);
          expect(find.text('Install the Codex adapter?'), findsOne);
          await tester.tap(find.text('Use terminal CLI'));
          await tester.pumpAndSettle();
          expect(installs, 0);
          expect(results.single, (override: null, terminal: true));
          return;
        }
        if (choice != 'Install and start') {
          expect(installs, 0);
          expect(
            results.single,
            choice == 'Cancel' ? isNull : (override: null, terminal: true),
          );
          return;
        }
        expect(installs, 1);
        expect(find.text('Could not install Codex adapter'), findsOneWidget);
        expect(
          installExit == 0
              ? find.textContaining('codex-acp is not on this host’s PATH')
              : find.text('npm error code EACCES'),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(results.single, isNull);
      });
    }

    for (final windows in [false, true]) {
      for (final (verdict, choice, installExit) in [
        ('missing', 'Install and start', 0),
        ('missing', 'Install and start', 1),
        ('missing', 'Cancel', null),
        ('ready', null, null),
      ]) {
        testWidgets('Hermes launch checks ACP support: windows=$windows '
            'verdict=$verdict choice=$choice installExit=$installExit', (
          tester,
        ) async {
          final client = MockSshClient();
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.6',
          );
          final prefix = windows ? 'C:/tools' : '/opt/tools';
          var checks = 0;
          var installs = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = decodeEncodedPowerShell(
                  invocation.positionalArguments.single as String,
                );
                var stdout = '';
                var stderr = '';
                var exitCode = 0;
                if (command.contains('__monkeyssh_acp_support__')) {
                  checks++;
                  stdout = '__monkeyssh_acp_support__=$verdict\n';
                } else if (command.contains('pyvenv.cfg')) {
                  installs++;
                  exitCode = installExit!;
                  if (exitCode == 0) {
                    stdout = 'Hermes ACP check OK\n';
                  } else {
                    stderr = 'Neither pip nor uv can install into /x/python\n';
                  }
                } else if (command.contains('hermes-agent')) {
                  stdout = 'hermes\u001f$prefix/hermes\n';
                }
                // Anything else is profile discovery: no profiles, no picker.
                final channel = MockSSHSession();
                when(() => channel.stdout).thenAnswer(
                  (_) => Stream<Uint8List>.value(
                    Uint8List.fromList(utf8.encode(stdout)),
                  ),
                );
                when(() => channel.stderr).thenAnswer(
                  (_) => Stream<Uint8List>.value(
                    Uint8List.fromList(utf8.encode(stderr)),
                  ),
                );
                when(() => channel.done).thenAnswer((_) async {});
                when(() => channel.exitCode).thenReturn(exitCode);
                when(channel.close).thenReturn(null);
                return channel;
              });
          final session = SshSession(
            connectionId: 94,
            hostId: 3,
            client: client,
            config: const SshConnectionConfig(
              hostname: 'example.test',
              port: 22,
              username: 'dev',
            ),
          );
          final results = <({AcpLaunchCommand? override, bool terminal})?>[];
          await tester.pumpWidget(
            MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async => results.add(
                      await resolveAcpRemoteProviderLaunch(
                        context: context,
                        session: session,
                        provider: acpHermesProvider,
                        canUseTerminalCli: true,
                        requireAgentManagementAccess: () async => true,
                      ),
                    ),
                    child: const Text('Launch'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Launch'));
          await tester.pumpAndSettle();

          final launched = ['$prefix/hermes', '--profile', 'default', 'acp'];
          if (choice == null) {
            expect(find.text('Hermes needs ACP support'), findsNothing);
            expect(results.single!.override!.argv, launched);
          } else {
            expect(find.text('Hermes needs ACP support'), findsOneWidget);
            expect(find.text('Use terminal CLI'), findsNothing);
            await tester.tap(find.text(choice));
            await tester.pumpAndSettle();
            if (choice == 'Cancel') {
              expect(installs, 0);
              expect(results.single, isNull);
              return;
            }
            expect(installs, 1);
            if (installExit != 0) {
              expect(
                find.text('Could not install Hermes ACP support'),
                findsOneWidget,
              );
              expect(
                find.text('Neither pip nor uv can install into /x/python'),
                findsOneWidget,
              );
              await tester.tap(find.text('Close'));
              await tester.pumpAndSettle();
              expect(results.single, isNull);
              return;
            }
            expect(results.single!.override!.argv, launched);
          }
          // A passing check or install is remembered for the session.
          await tester.tap(find.text('Launch'));
          await tester.pumpAndSettle();
          expect(results, hasLength(2));
          expect(results.last!.override!.argv, launched);
          expect(checks, 1);
          expect(installs, choice == null ? 0 : 1);
        });
      }
    }

    testWidgets('an app lock during the install leaves other routes alone', (
      tester,
    ) async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      final install = Completer<void>();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final command = invocation.positionalArguments.single as String;
        final channel = MockSessionWithChannel();
        var stdout = '';
        var done = Future<void>.value();
        if (command.contains('__monkeyssh_acp_support__')) {
          stdout = '__monkeyssh_acp_support__=missing\n';
        } else if (command.contains('pyvenv.cfg')) {
          stdout = 'Hermes ACP check OK\n';
          done = install.future;
        } else if (command.contains('hermes-agent')) {
          stdout = 'hermes\u001f/opt/tools/hermes\n';
        }
        when(() => channel.stdout).thenAnswer(
          (_) =>
              Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(stdout))),
        );
        when(() => channel.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => channel.done).thenAnswer((_) => done);
        when(() => channel.exitCode).thenReturn(0);
        when(channel.close).thenReturn(null);
        return channel;
      });
      final session = SshSession(
        connectionId: 96,
        hostId: 3,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );
      final results = <({AcpLaunchCommand? override, bool terminal})?>[];
      final navigatorKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigatorKey,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async => results.add(
                  await resolveAcpRemoteProviderLaunch(
                    context: context,
                    session: session,
                    provider: acpHermesProvider,
                    canUseTerminalCli: true,
                    requireAgentManagementAccess: () async => true,
                  ),
                ),
                child: const Text('Launch'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install and start'));
      await tester.pump();
      expect(find.text('Installing Hermes ACP support…'), findsOneWidget);

      // Locking replaces the route stack, taking the dialog with it.
      unawaited(
        navigatorKey.currentState!.pushAndRemoveUntil(
          MaterialPageRoute<void>(builder: (_) => const Text('Locked')),
          (_) => false,
        ),
      );
      await tester.pumpAndSettle();
      install.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('Locked'), findsOneWidget);
      expect(results, hasLength(1));
    });

    testWidgets('a hung Hermes ACP check frees its channel and launches', (
      tester,
    ) async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      final hungStdout = StreamController<Uint8List>();
      addTearDown(hungStdout.close);
      final hungDone = Completer<void>();
      MockSessionWithChannel? checkChannel;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            final channel = MockSessionWithChannel();
            if (command.contains('__monkeyssh_acp_support__')) {
              checkChannel = channel;
              when(() => channel.stdout).thenAnswer((_) => hungStdout.stream);
              when(() => channel.done).thenAnswer((_) => hungDone.future);
            } else {
              final output = command.contains('hermes-agent')
                  ? 'hermes\u001f/opt/tools/hermes\n'
                  : '';
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(utf8.encode(output)),
                ),
              );
              when(() => channel.done).thenAnswer((_) async {});
            }
            when(() => channel.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.exitCode).thenReturn(0);
            when(channel.close).thenReturn(null);
            return channel;
          });
      final session = SshSession(
        connectionId: 95,
        hostId: 3,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );
      final results = <({AcpLaunchCommand? override, bool terminal})?>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async => results.add(
                  await resolveAcpRemoteProviderLaunch(
                    context: context,
                    session: session,
                    provider: acpHermesProvider,
                    canUseTerminalCli: true,
                    requireAgentManagementAccess: () async => true,
                  ),
                ),
                child: const Text('Launch'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Launch'));
      await tester.pump();
      expect(checkChannel, isNotNull);
      expect(results, isEmpty);

      // The check times out, then the channel ignores EOF past the grace.
      await tester.pump(const Duration(seconds: 31));
      await tester.pump(abandonedSshExecCloseGrace);
      await tester.pumpAndSettle();

      verify(checkChannel!.channel.destroy).called(1);
      expect(find.text('Hermes needs ACP support'), findsNothing);
      expect(results.single!.override!.argv, [
        '/opt/tools/hermes',
        '--profile',
        'default',
        'acp',
      ]);
    });

    test('ACP executable prewarm is reused during the launch window', () async {
      final client = MockSshClient();
      final executedCommands = <String>[];
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        executedCommands.add(invocation.positionalArguments.single as String);
        final channel = MockSSHSession();
        final output = [
          'cursor-agent\u001f/Users/demo/.local/bin/cursor-agent',
          'npx\u001f/opt/homebrew/bin/npx',
        ].join('\n');
        when(() => channel.stdout).thenAnswer(
          (_) =>
              Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(output))),
        );
        when(() => channel.stderr)
            .thenAnswer((_) => const Stream<Uint8List>.empty());
        when(() => channel.done).thenAnswer((_) async {});
        when(() => channel.exitCode).thenReturn(0);
        when(channel.close).thenReturn(null);
        return channel;
      });
      final session = SshSession(
        connectionId: 91,
        hostId: 3,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );

      await prewarmAcpRemoteExecutables(session);
      await prewarmAcpRemoteExecutables(session);

      expect(executedCommands, hasLength(1));
      expect(executedCommands.single, contains('cursor-agent'));
      expect(executedCommands.single, contains('claude-agent-acp'));
      expect(executedCommands.single, contains('npx'));
    });

    group('starting an agent found earlier', () {
      late DateTime now;
      late _LoginShellHost host;

      setUp(() {
        now = DateTime(2026);
        host = _LoginShellHost();
      });

      Future<T> later<T>(Future<T> Function() body, {int seconds = 0}) {
        now = now.add(Duration(seconds: seconds));
        return withClock(Clock(() => now), body);
      }

      Future<Map<String, String>> launch({int seconds = 31}) => later(
        () => loadAcpRemoteExecutables(
          host.session,
          launching: acpClaudeAgentProvider,
        ),
        seconds: seconds,
      );

      /// The first lookup, which nothing can spare.
      Future<void> lookUp() async {
        final first = launch(seconds: 0);
        await pumpEventQueue();
        host.answer({
          'claude-agent-acp': '/a/claude-agent-acp',
          'agent': '/a/agent',
        });
        expect(
          await first,
          containsPair('claude-agent-acp', '/a/claude-agent-acp'),
        );
        expect(host.stats, isEmpty);
      }

      test('does not wait for the login shell again', () async {
        await lookUp();
        // Within half a minute the lookup counts as it is.
        await launch(seconds: 10);
        expect(host.stats, isEmpty);
        expect(host.shells, 1);

        // The shell of this lookup never ends.
        final found = await launch();
        expect(found, containsPair('claude-agent-acp', '/a/claude-agent-acp'));
        expect(host.stats, ['/a/claude-agent-acp']);
        expect(host.shells, 2);

        // A second chat shares the running lookup.
        expect(
          await launch(),
          containsPair('claude-agent-acp', '/a/claude-agent-acp'),
        );
        expect(host.shells, 2);
      });

      for (final (change, apply) in <(String, void Function(_LoginShellHost))>[
        ('is gone', (host) => host.files.remove('/a/claude-agent-acp')),
        ('cannot run', (host) => host.files['/a/claude-agent-acp'] = 0x81a4),
        (
          'may be off limits to this user',
          (host) => host.files['/a/claude-agent-acp'] = 0x81a1,
        ),
        (
          'is a folder now',
          (host) => host.files['/a/claude-agent-acp'] = 0x41ed,
        ),
        ('cannot be checked', (host) => host.sftpFails = true),
      ]) {
        test('looks again when it $change', () async {
          await lookUp();
          apply(host);
          var done = false;
          final found = launch().whenComplete(() => done = true);
          await pumpEventQueue();
          expect(done, isFalse);
          host.answer({'claude-agent-acp': '/b/claude-agent-acp'});
          expect(
            await found,
            containsPair('claude-agent-acp', '/b/claude-agent-acp'),
          );
        });
      }

      test('looks again when a program it needs is gone', () async {
        Future<Map<String, String>> launchMuse(int seconds) => later(
          () => loadAcpRemoteExecutables(
            host.session,
            launching: acpMuseCodeProvider,
          ),
          seconds: seconds,
        );
        final first = launchMuse(0);
        await pumpEventQueue();
        host.answer({'muse': '/a/muse', 'muse-code-acp': '/a/muse-code-acp'});
        await first;
        // The adapter is still there, but not the agent it runs.
        final found = launchMuse(31);
        await pumpEventQueue();
        expect(host.stats, unorderedEquals(['/a/muse', '/a/muse-code-acp']));
        host.answer({'muse-code-acp': '/a/muse-code-acp'});
        expect(await found, {'muse-code-acp': '/a/muse-code-acp'});
      });

      testWidgets('asks to install an agent removed since', (tester) async {
        final launches = <AcpLaunchCommand?>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async => launches.add(
                    (await resolveAcpRemoteProviderLaunch(
                      context: context,
                      session: host.session,
                      provider: acpMuseCodeProvider,
                      canUseTerminalCli: true,
                      requireAgentManagementAccess: () async => true,
                    ))?.override,
                  ),
                  child: const Text('Launch'),
                ),
              ),
            ),
          ),
        );
        host.files['/a/muse'] = 0x81ed;
        await tester.tap(find.text('Launch'));
        await tester.pump();
        host.answer({'muse': '/a/muse', 'muse-code-acp': '/a/muse-code-acp'});
        await tester.pumpAndSettle();
        expect(launches.single!.argv, ['/a/muse-code-acp']);

        await tester.pump(const Duration(seconds: 31));
        await tester.tap(find.text('Launch'));
        await tester.pumpAndSettle();
        // This lookup is still running.
        expect(host.shells, 2);
        expect(launches, hasLength(2));
        expect(launches.last!.argv, ['/a/muse-code-acp']);

        host.files.remove('/a/muse');
        await tester.tap(find.text('Launch'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        host.answer({'muse-code-acp': '/a/muse-code-acp'});
        await tester.pumpAndSettle();
        expect(find.text('Muse Code unavailable'), findsOneWidget);
        expect(find.textContaining('Install muse'), findsOneWidget);
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();
        expect(launches, hasLength(3));
        expect(launches.last, isNull);
      });

      test('learns of a changed PATH in the background', () async {
        await lookUp();
        host.files['/b/claude-agent-acp'] = 0x81ed;
        expect(
          await launch(),
          containsPair('claude-agent-acp', '/a/claude-agent-acp'),
        );
        host.answer({'claude-agent-acp': '/b/claude-agent-acp'});
        await pumpEventQueue();
        expect(
          await launch(seconds: 1),
          containsPair('claude-agent-acp', '/b/claude-agent-acp'),
        );
      });

      test('takes the lookup when that ends before the check', () async {
        await lookUp();
        host.statGate = Completer<void>();
        final found = launch();
        await pumpEventQueue();
        host.answer({'claude-agent-acp': '/b/claude-agent-acp'});
        expect(
          await found,
          containsPair('claude-agent-acp', '/b/claude-agent-acp'),
        );
      });

      test('keeps what it knows when a later lookup breaks off', () async {
        await lookUp();
        await launch();
        host.answer({'npm': '/a/npm'}, complete: false);
        await pumpEventQueue();
        expect(
          await launch(seconds: 1),
          containsPair('claude-agent-acp', '/a/claude-agent-acp'),
        );
      });

      test('looks again after an install or update', () async {
        await lookUp();
        invalidateAcpRemoteExecutables(host.session);
        final found = launch();
        await pumpEventQueue();
        expect(host.stats, isEmpty);
        host.answer({'claude-agent-acp': '/b/claude-agent-acp'});
        expect(
          await found,
          containsPair('claude-agent-acp', '/b/claude-agent-acp'),
        );
      });

      test('looks again for an agent it had not found', () async {
        await lookUp();
        final found = later(
          () => loadAcpRemoteExecutables(
            host.session,
            launching: acpCodexProvider,
          ),
          seconds: 31,
        );
        await pumpEventQueue();
        expect(host.stats, isEmpty);
        host.answer({'codex': '/a/codex', 'codex-acp': '/a/codex-acp'});
        expect(await found, containsPair('codex-acp', '/a/codex-acp'));
      });

      test('never uses what another connection found', () async {
        await lookUp();
        final other = _LoginShellHost(connectionId: 99);
        final found = later(
          () => loadAcpRemoteExecutables(
            other.session,
            launching: acpClaudeAgentProvider,
          ),
          seconds: 31,
        );
        await pumpEventQueue();
        expect(other.stats, isEmpty);
        other.answer({'claude-agent-acp': '/c/claude-agent-acp'});
        expect(
          await found,
          containsPair('claude-agent-acp', '/c/claude-agent-acp'),
        );
      });

      test('checks Windows programs without execute bits', () async {
        host = _LoginShellHost(windows: true);
        final first = launch(seconds: 0);
        await pumpEventQueue();
        host.answer({'claude-agent-acp': 'C:/npm/claude-agent-acp.cmd'});
        await first;
        // Windows need not report POSIX execute bits.
        host.files['C:/npm/claude-agent-acp.cmd'] = 0x8000;
        expect(
          await launch(),
          containsPair('claude-agent-acp', 'C:/npm/claude-agent-acp.cmd'),
        );
        expect(host.stats, ['C:/npm/claude-agent-acp.cmd']);
      });
    });

    test('handoff agent IDs come from the shared agent catalog', () {
      for (final provider in acpBuiltinProviders) {
        expect(
          RemoteAcpHandoffAgents.agentId(provider),
          agentDescriptorFor(provider.tool).identity.handoffId,
          reason: provider.id,
        );
      }
    });

    test('RemoteAcpHandoffAgents passes OPENCODE_PERMISSION in YOLO mode and '
        'keeps safeCommand non-YOLO', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            final channel = MockSSHSession();
            when(() => channel.stdout).thenAnswer(
              (_) => Stream<Uint8List>.value(
                Uint8List.fromList(
                  utf8.encode(
                    'opencode\u001f/usr/local/bin/opencode\n'
                    '$acpExecutableProbeCompleteMarker\n',
                  ),
                ),
              ),
            );
            when(() => channel.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => channel.done).thenAnswer((_) async {});
            when(() => channel.exitCode).thenReturn(0);
            when(channel.close).thenReturn(null);
            return channel;
          });
      final session = SshSession(
        connectionId: 92,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      );
      final discovery = RemoteAcpHandoffAgents(sessionFor: (_) => session);
      final yoloAgents = await discovery.list(7, startInYoloMode: true);
      final opencode = yoloAgents.singleWhere((a) => a.id == 'opencode');
      expect(opencode.command, contains('OPENCODE_PERMISSION='));
      expect(opencode.command, contains('allow'));
      expect(opencode.safeCommand, isNotNull);
      expect(opencode.safeCommand, isNot(contains('OPENCODE_PERMISSION')));
    });

    test(
      'selects Cursor sign-in vs keychain unlock recovery by error kind',
      () async {
        expect(
          acpTerminalAuthCommandFor(
            AcpBuiltinProviderIds.cursorAgent,
            errorKind: AcpSessionErrorKind.authenticationRequired,
          )?.argv,
          ['cursor-agent', 'login'],
        );
        expect(
          acpTerminalAuthCommandFor(
            AcpBuiltinProviderIds.cursorAgent,
            errorKind: AcpSessionErrorKind.keychainLocked,
          )?.argv,
          ['monkeymux', 'cursor-agent-auth'],
        );
        expect(
          acpTerminalAuthCommandFor(
            AcpBuiltinProviderIds.copilotCli,
            errorKind: AcpSessionErrorKind.keychainLocked,
          ),
          isNull,
        );

        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          _,
        ) async {
          final channel = MockSSHSession();
          when(() => channel.stdout).thenAnswer(
            (_) => Stream<Uint8List>.value(
              Uint8List.fromList(utf8.encode('agent\u001f/opt/tools/agent\n')),
            ),
          );
          when(() => channel.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => channel.done).thenAnswer((_) async {});
          when(() => channel.exitCode).thenReturn(0);
          when(channel.close).thenReturn(null);
          return channel;
        });
        final session = SshSession(
          connectionId: 93,
          hostId: 3,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );

        final signIn = await resolveAcpTerminalAuthCommand(
          providerId: AcpBuiltinProviderIds.cursorAgent,
          session: session,
          errorKind: AcpSessionErrorKind.authenticationRequired,
        );
        expect(signIn?.argv, ['agent', 'login']);

        final unlock = await resolveAcpTerminalAuthCommand(
          providerId: AcpBuiltinProviderIds.cursorAgent,
          session: session,
          errorKind: AcpSessionErrorKind.keychainLocked,
        );
        expect(unlock?.argv, ['monkeymux', 'cursor-agent-auth']);

        final copilotKeychain = await resolveAcpTerminalAuthCommand(
          providerId: AcpBuiltinProviderIds.copilotCli,
          session: session,
          errorKind: AcpSessionErrorKind.keychainLocked,
        );
        expect(copilotKeychain, isNull);

        // When Grok shadows cursor-agent on PATH, the probe marks the later
        // genuine binary as an override so sign-in preserves its absolute path.
        final shadowedClient = MockSshClient();
        when(() => shadowedClient.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_9.6');
        when(() => shadowedClient.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = MockSSHSession();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(
                    utf8.encode(
                      'cursor-agent\u001f/Users/dev/.local/bin/cursor-agent\u001foverride\n',
                    ),
                  ),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
        final shadowedSession = SshSession(
          connectionId: 94,
          hostId: 3,
          client: shadowedClient,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );
        final shadowedSignIn = await resolveAcpTerminalAuthCommand(
          providerId: AcpBuiltinProviderIds.cursorAgent,
          session: shadowedSession,
          errorKind: AcpSessionErrorKind.authenticationRequired,
        );
        expect(shadowedSignIn?.argv, [
          '/Users/dev/.local/bin/cursor-agent',
          'login',
        ]);
      },
    );

    testWidgets(
      'Muse sign-in recovery preserves MUSE_CODE_EXECUTABLE path with spaces and quotes it when copying',
      (tester) async {
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = MockSSHSession();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(
                    utf8.encode(
                      'muse-code-acp\u001f/opt/tools/muse-code-acp\n'
                      'muse\u001f/opt/My Tools/muse\u001foverride\n'
                      '$acpExecutableProbeCompleteMarker\n',
                    ),
                  ),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
        final session = SshSession(
          connectionId: 94,
          hostId: 7,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.test',
            port: 22,
            username: 'dev',
          ),
        );

        final resolved = await resolveAcpTerminalAuthCommand(
          providerId: AcpBuiltinProviderIds.museCode,
          session: session,
        );
        expect(resolved?.argv, ['/opt/My Tools/muse', 'login']);
        expect(
          formatAcpTerminalAuthCommand(resolved!),
          "'/opt/My Tools/muse' login",
        );

        final sshService = MockSshService();
        when(() => sshService.getSessionsForHost(7)).thenReturn([session]);
        final monkeyMuxService = MockMonkeyMuxService();
        String? copied;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        late WidgetRef capturedRef;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              sshServiceProvider.overrideWithValue(sshService),
              monkeyMuxServiceProvider.overrideWithValue(monkeyMuxService),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    capturedRef = ref;
                    return const SizedBox();
                  },
                ),
              ),
            ),
          ),
        );
        await copyAcpTerminalAuthCommand(
          tester.element(find.byType(Scaffold)),
          capturedRef,
          providerId: AcpBuiltinProviderIds.museCode,
          hostId: 7,
        );
        expect(copied, "'/opt/My Tools/muse' login");
      },
    );

    test('formatAcpTerminalAuthCommand quotes POSIX and Windows recovery paths safely', () {
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: "/opt/Bob's Tools/muse",
            arguments: const ['login'],
          ),
        ),
        "'/opt/Bob'\"'\"'s Tools/muse' login",
      );
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: '/opt/tools/opencode2',
            arguments: const ['auth', 'login'],
          ),
        ),
        '/opt/tools/opencode2 auth login',
      );
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: 'C:/tools/opencode2.exe',
            arguments: const ['auth', 'login'],
          ),
          windows: true,
        ),
        r'C:\tools\opencode2.exe auth login',
      );
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: 'C:/Program Files/My Tools/muse.exe',
            arguments: const ['login'],
          ),
          windows: true,
        ),
        'powershell -NoProfile -Command '
        r'''"& 'C:\Program Files\My Tools\muse.exe' login"''',
      );
      final withDollar = formatAcpTerminalAuthCommand(
        AcpLaunchCommand(
          executable: r'C:/My $Tools/muse.exe',
          arguments: const ['login'],
        ),
        windows: true,
      );
      expect(
        decodeEncodedPowerShell(withDollar),
        r"& 'C:\My $Tools\muse.exe' login",
      );
      // Never emit a bare `.ps1` shim path on Windows (fails in cmd.exe and
      // under restricted PowerShell execution policies); wrap in PowerShell
      // with ExecutionPolicy Bypass so overridden/shadowed shims still invoke
      // the detected target instead of a shadowing PATH alias.
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: 'C:/Users/dev/AppData/Roaming/npm/muse.ps1',
            arguments: const ['login'],
          ),
          windows: true,
        ),
        'powershell -NoProfile -ExecutionPolicy Bypass -Command '
        r'''"& 'C:\Users\dev\AppData\Roaming\npm\muse.ps1' login"''',
      );
      expect(
        formatAcpTerminalAuthCommand(
          AcpLaunchCommand(
            executable: r'C:\My Tools\cursor-agent.PS1',
            arguments: const ['login'],
          ),
          windows: true,
        ),
        'powershell -NoProfile -ExecutionPolicy Bypass -Command '
        r'''"& 'C:\My Tools\cursor-agent.PS1' login"''',
      );
      final ps1WithDollar = formatAcpTerminalAuthCommand(
        AcpLaunchCommand(
          executable: r'C:/My $Tools/cursor-agent.ps1',
          arguments: const ['login'],
        ),
        windows: true,
      );
      expect(ps1WithDollar, contains('-ExecutionPolicy Bypass'));
      expect(
        decodeEncodedPowerShell(ps1WithDollar),
        r"& 'C:\My $Tools\cursor-agent.ps1' login",
      );
    });

    test('Windows terminal sign-in keeps bare names on PATH and preserves safe absolute invocations for overrides and shadowed Cursor shims', () async {
      SshSession buildWindowsSession(int connectionId, String probeOutput) {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = MockSSHSession();
              when(() => channel.stdout).thenAnswer(
                (_) => Stream<Uint8List>.value(
                  Uint8List.fromList(
                    utf8.encode(
                      '$probeOutput\n$acpExecutableProbeCompleteMarker\n',
                    ),
                  ),
                ),
              );
              when(() => channel.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => channel.done).thenAnswer((_) async {});
              when(() => channel.exitCode).thenReturn(0);
              when(channel.close).thenReturn(null);
              return channel;
            });
        return SshSession(
          connectionId: connectionId,
          hostId: 7,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'win.example.test',
            port: 22,
            username: 'dev',
          ),
        );
      }

      // Standard PATH npm `.ps1` shims emit bare commands.
      final pathSession = buildWindowsSession(
        96,
        'opencode2\u001fC:/Users/dev/AppData/Roaming/npm/opencode2.ps1\n'
        'agent\u001fC:/Users/dev/AppData/Roaming/npm/agent.ps1\n'
        'muse\u001fC:/Users/dev/AppData/Roaming/npm/muse.ps1',
      );
      final openCode = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.openCode,
        session: pathSession,
      );
      expect(
        formatAcpTerminalAuthCommand(openCode!, windows: true),
        'opencode2 auth login',
      );
      final cursor = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.cursorAgent,
        session: pathSession,
      );
      expect(
        formatAcpTerminalAuthCommand(cursor!, windows: true),
        'agent login',
      );
      final museOnPath = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.museCode,
        session: pathSession,
      );
      expect(
        formatAcpTerminalAuthCommand(museOnPath!, windows: true),
        'muse login',
      );

      // Windows `.ps1` explicit override preserves the target path via
      // PowerShell with ExecutionPolicy Bypass instead of dropping to PATH.
      final ps1OverrideSession = buildWindowsSession(
        97,
        'muse\u001fC:/My Tools/muse.ps1\u001foverride',
      );
      final musePs1Override = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.museCode,
        session: ps1OverrideSession,
      );
      expect(musePs1Override?.argv, ['C:/My Tools/muse.ps1', 'login']);
      expect(
        formatAcpTerminalAuthCommand(musePs1Override!, windows: true),
        'powershell -NoProfile -ExecutionPolicy Bypass -Command '
        r'''"& 'C:\My Tools\muse.ps1' login"''',
      );

      // Shadowed Windows Cursor resolved to its companion `.cmd` launcher keeps
      // its absolute `.cmd` path so sign-in does not invoke Grok.
      final shadowedCursorCmdSession = buildWindowsSession(
        99,
        'cursor-agent\u001fC:/Users/dev/AppData/Local/cursor-agent/cursor-agent.cmd\u001foverride',
      );
      final shadowedCursorCmd = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.cursorAgent,
        session: shadowedCursorCmdSession,
      );
      expect(shadowedCursorCmd?.argv, [
        'C:/Users/dev/AppData/Local/cursor-agent/cursor-agent.cmd',
        'login',
      ]);
      expect(
        formatAcpTerminalAuthCommand(shadowedCursorCmd!, windows: true),
        r'C:\Users\dev\AppData\Local\cursor-agent\cursor-agent.cmd login',
      );

      // Shadowed Windows Cursor `.ps1`-only shim preserves its absolute path
      // wrapped in PowerShell with ExecutionPolicy Bypass instead of dropping
      // back to bare `agent` / `cursor-agent` (which would invoke Grok).
      final shadowedCursorPs1Session = buildWindowsSession(
        100,
        'agent\u001fC:/Users/dev/AppData/Local/cursor-agent/agent.ps1\u001foverride',
      );
      final shadowedCursorPs1 = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.cursorAgent,
        session: shadowedCursorPs1Session,
      );
      expect(shadowedCursorPs1?.argv, [
        'C:/Users/dev/AppData/Local/cursor-agent/agent.ps1',
        'login',
      ]);
      expect(
        formatAcpTerminalAuthCommand(shadowedCursorPs1!, windows: true),
        'powershell -NoProfile -ExecutionPolicy Bypass -Command '
        r'''"& 'C:\Users\dev\AppData\Local\cursor-agent\agent.ps1' login"''',
      );

      // Windows `.exe` / `.cmd` explicit override outside PATH keeps quoted path.
      final exeOverrideSession = buildWindowsSession(
        98,
        'muse\u001fC:/My Tools/muse.exe\u001foverride',
      );
      final museExeOverride = await resolveAcpTerminalAuthCommand(
        providerId: AcpBuiltinProviderIds.museCode,
        session: exeOverrideSession,
      );
      expect(museExeOverride?.argv, ['C:/My Tools/muse.exe', 'login']);
      expect(
        formatAcpTerminalAuthCommand(museExeOverride!, windows: true),
        'powershell -NoProfile -Command '
        r'''"& 'C:\My Tools\muse.exe' login"''',
      );
    });
  });
}

/// A host whose executable lookups end when a test answers them.
class _LoginShellHost {
  _LoginShellHost({int connectionId = 98, bool windows = false}) {
    when(() => _client.remoteVersion).thenReturn(
      windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.6',
    );
    when(() => _client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          shells++;
          _output = StreamController<Uint8List>();
          final (stream, done) = (_output.stream, _output.done);
          final channel = MockSSHSession();
          when(() => channel.stdout).thenAnswer((_) => stream);
          when(() => channel.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => channel.done).thenAnswer((_) => done);
          when(() => channel.exitCode).thenReturn(0);
          when(channel.close).thenReturn(null);
          return channel;
        });
    when(_client.sftp).thenAnswer((_) async => _sftp);
    when(() => _sftp.stat(any())).thenAnswer((call) async {
      final path = call.positionalArguments.single as String;
      stats.add(path);
      await statGate?.future;
      final mode = files[path];
      if (sftpFails || mode == null) {
        return Future.error(
          SftpStatusError(SftpStatusCode.noSuchFile, 'No such file'),
        );
      }
      return SftpFileAttrs(mode: SftpFileMode.value(mode));
    });
    session = SshSession(
      connectionId: connectionId,
      hostId: 3,
      client: _client,
      config: const SshConnectionConfig(
        hostname: 'example.test',
        port: 22,
        username: 'dev',
      ),
    );
  }

  final _client = MockSshClient();
  final _sftp = MockSftpClient();
  late final SshSession session;
  late StreamController<Uint8List> _output;

  /// Modes by path: regular files anyone can run, unless a test says so.
  final files = <String, int>{
    '/a/claude-agent-acp': 0x81ed,
    '/a/muse-code-acp': 0x81ed,
  };
  final stats = <String>[];
  Completer<void>? statGate;
  bool sftpFails = false;
  int shells = 0;

  /// Ends the running lookup with [found].
  void answer(Map<String, String> found, {bool complete = true}) {
    _output.add(
      utf8.encode(
        [
          for (final MapEntry(:key, :value) in found.entries)
            '$key\u001f$value',
          if (complete) acpExecutableProbeCompleteMarker,
          '',
        ].join('\n'),
      ),
    );
    unawaited(_output.close());
  }
}
