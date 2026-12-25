// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/widgets/acp_connection_support.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

/// A client of a Unix or [windows] host that cannot run anything yet.
MockSshClient _client({bool windows = false}) {
  final client = MockSshClient();
  when(() => client.remoteVersion).thenReturn(
    windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.6',
  );
  return client;
}

SshSession _session(MockSshClient client, int connectionId, {int hostId = 3}) =>
    SshSession(
      connectionId: connectionId,
      hostId: hostId,
      client: client,
      config: const SshConnectionConfig(
        hostname: 'example.test',
        port: 22,
        username: 'dev',
      ),
    );

/// The channel of a command that prints [stdout] and [stderr] and exits with
/// [exitCode] at once, or when [done] completes.
SSHSession _channel({
  String stdout = '',
  String stderr = '',
  int exitCode = 0,
  Future<void>? done,
}) {
  Stream<Uint8List> output(String text) => text.isEmpty
      ? const Stream.empty()
      : Stream.value(Uint8List.fromList(utf8.encode(text)));
  final channel = MockSessionWithChannel();
  when(() => channel.stdout).thenAnswer((_) => output(stdout));
  when(() => channel.stderr).thenAnswer((_) => output(stderr));
  when(() => channel.done).thenAnswer((_) => done ?? Future.value());
  when(() => channel.exitCode).thenReturn(exitCode);
  when(channel.close).thenReturn(null);
  return channel;
}

/// Shows a Launch button for [provider]. The returned list gets the result of
/// each launch.
Future<List<({AcpLaunchCommand? override, bool terminal})?>> _pumpLaunchButton(
  WidgetTester tester,
  SshSession session,
  AcpBuiltinProvider provider, {
  Future<bool> Function()? requireAccess,
}) async {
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
                requireAgentManagementAccess: requireAccess ?? () async => true,
              ),
            ),
            child: const Text('Launch'),
          ),
        ),
      ),
    ),
  );
  return results;
}

void registerAcpConnectionSupportTests() {
  group('acp_connection_support', () {
    tearDown(resetQueuedSshExecsForTesting);
    for (final windows in [false, true]) {
      for (final executable in ['opencode2', 'opencode', 'open-code']) {
        test(
          'OpenCode sign-in uses cached launch probe: windows=$windows executable=$executable',
          () async {
            final client = _client(windows: windows);
            final prefix = windows ? 'C:/tools' : '/opt/tools';
            var probes = 0;
            when(
              () => client.execute(any(), pty: any(named: 'pty')),
            ).thenAnswer((_) async {
              probes++;
              final output =
                  '$executable\u001f$prefix/$executable\n'
                  '${executable == 'opencode2' ? 'opencode\u001f$prefix/opencode\n' : ''}';
              return _channel(stdout: output);
            });
            final session = _session(client, 92);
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
            final client = _client(windows: windows);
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
              return _channel(
                stdout: help
                    ? ''
                    : '${installed ? '$executable\u001f$prefix/$executable\n' : ''}'
                          'npx\u001f$prefix/npx\nagy-acp\u001f$prefix/agy-acp\n'
                          '$acpExecutableProbeCompleteMarker\n',
                // agy prints its subcommand list to stderr.
                stderr: help
                    ? 'Available subcommands:\n  help   Show help\n${native ? '  acp    Start the ACP server\n' : ''}'
                    : '',
              );
            });
            final session = _session(client, 95);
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
        final client = _client();
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async =>
              _channel(stdout: '$installed\u001f/opt/tools/$installed\n'),
        );
        final session = _session(client, 93);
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
              final client = _client(windows: windows);
              final prefix = windows ? 'C:/tools' : '/opt/tools';
              when(() => client.execute(any(), pty: any(named: 'pty')))
                  .thenAnswer((invocation) async {
                    final command = decodeEncodedPowerShell(
                      invocation.positionalArguments.single as String,
                    );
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
                    return _channel(stdout: output);
                  });
              final session = _session(client, 1, hostId: 1);
              final results = await _pumpLaunchButton(
                tester,
                session,
                acpMuseCodeProvider,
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
                expect(results.single, isNull);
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
                expect(results.single!.terminal, isFalse);
                expect(results.single!.override!.argv, [
                  '$prefix/muse-code-acp',
                ]);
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
          final client = _client(windows: windows);
          final prefix = windows ? 'C:/tools' : '/opt/tools';
          var installs = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.single as String;
                var stdout =
                    'npm\u001f$prefix/npm\n$acpExecutableProbeCompleteMarker\n';
                if (command == expected) {
                  installs++;
                  stdout = '';
                } else if (installs > 0) {
                  stdout += '$executable\u001f$prefix/$executable\n';
                }
                return _channel(stdout: stdout);
              });
          final session = _session(client, 98);
          final results = await _pumpLaunchButton(tester, session, provider);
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
        final client = _client();
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _channel(stdout: '$acpExecutableProbeCompleteMarker\n'),
        );
        final session = _session(client, 100);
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
      final client = _client();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            await reply.future;
            return _channel(
              stdout:
                  '__MONKEYSSH_ACP_PROFILE__\u001fdefault\u001f0\n'
                  '__MONKEYSSH_ACP_PROFILE__\u001fwork\u001f1\n',
            );
          });
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      var here = true;
      final profile = selectAcpLaunchProfile(
        context: tester.element(find.byType(Scaffold)),
        session: _session(client, 98),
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
      final client = _client();
      // The shell died before the probe printed anything.
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => _channel());
      final session = _session(client, 99);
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
        final client = _client();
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
          return _channel(stdout: stdout, stderr: stderr, exitCode: exitCode);
        });
        final session = _session(client, 97);
        // A narrow phone: the three actions must still fit.
        tester.view
          ..physicalSize = const Size(320, 640)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final results = await _pumpLaunchButton(
          tester,
          session,
          acpCodexProvider,
          requireAccess: () async {
            accessChecks++;
            return pro;
          },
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
          final client = _client(windows: windows);
          final prefix = windows ? 'C:/tools' : '/opt/tools';
          var checks = 0;
          var installs = 0;
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            invocation,
          ) async {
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
            return _channel(stdout: stdout, stderr: stderr, exitCode: exitCode);
          });
          final session = _session(client, 94);
          final results = await _pumpLaunchButton(
            tester,
            session,
            acpHermesProvider,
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
      final client = _client();
      final install = Completer<void>();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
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
            return _channel(stdout: stdout, done: done);
          });
      final session = _session(client, 96);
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
      final client = _client();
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
      final session = _session(client, 95);
      final results = await _pumpLaunchButton(
        tester,
        session,
        acpHermesProvider,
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
      final executedCommands = <String>[];
      final client = _client();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        executedCommands.add(invocation.positionalArguments.single as String);
        final output = [
          'cursor-agent\u001f/Users/demo/.local/bin/cursor-agent',
          'npx\u001f/opt/homebrew/bin/npx',
        ].join('\n');
        return _channel(stdout: output);
      });
      final session = _session(client, 91);

      await prewarmAcpRemoteExecutables(session);
      await prewarmAcpRemoteExecutables(session);

      expect(executedCommands, hasLength(1));
      expect(executedCommands.single, contains('cursor-agent'));
      expect(executedCommands.single, contains('claude-agent-acp'));
      expect(executedCommands.single, contains('npx'));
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

        final client = _client();
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _channel(stdout: 'agent\u001f/opt/tools/agent\n'),
        );
        final session = _session(client, 93);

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
        final shadowedClient = _client();
        when(() => shadowedClient.execute(any(), pty: any(named: 'pty')))
            .thenAnswer(
              (_) async => _channel(
                stdout: 'cursor-agent\u001f/Users/dev/.local/bin/cursor-agent\u001foverride\n',
              ),
            );
        final shadowedSession = _session(shadowedClient, 94);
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
        final client = _client();
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _channel(
            stdout:
                'muse-code-acp\u001f/opt/tools/muse-code-acp\n'
                'muse\u001f/opt/My Tools/muse\u001foverride\n'
                '$acpExecutableProbeCompleteMarker\n',
          ),
        );
        final session = _session(client, 94, hostId: 7);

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
        final client = _client(windows: true);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _channel(
            stdout: '$probeOutput\n$acpExecutableProbeCompleteMarker\n',
          ),
        );
        return _session(client, connectionId, hostId: 7);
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
