// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_outdated_restart.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

/// Registers tests from monkeymux_service_test.dart.
void registerDomainServicesMonkeymuxServiceTests() {
  group('monkeymux_service', () {
    group('short-lived exec deadlines', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      for (final operation in ['one-shot', 'server-status', 'helper-version']) {
        for (final opens in [false, true]) {
          testWidgets(
            '$operation bounds ${opens ? 'busy output' : 'channel opening'}',
            (tester) async {
              final client = MockSshClient();
              final installer = _MockMonkeyMuxInstaller();
              final session = _buildSession(client, connectionId: 88001);
              final service = MonkeyMuxService(installer: installer);
              final opening = Completer<SSHSession>();
              final stdout = StreamController<Uint8List>();
              final channel = _buildSilentControlSession(stdout);
              final underlying = MockUnderlyingSshChannel();
              when(() => channel.channel).thenReturn(underlying);
              when(
                () => installer.ensureInstalled(
                  session,
                  priority: SshExecPriority.normal,
                ),
              ).thenAnswer((_) async => _fakeInstallation);
              when(() => client.execute(any(), pty: any(named: 'pty')))
                  .thenAnswer(
                    (_) => opens ? Future.value(channel) : opening.future,
                  );
              final request = switch (operation) {
                'one-shot' => service.injectInput(session, 'work', 'x'),
                'server-status' => service.runningServerStatus(
                  session,
                  _fakeInstallation,
                  'work',
                ),
                _ => service.installedHelperVersion(session, _fakeInstallation),
              };
              final result = expectLater(
                request,
                operation == 'one-shot'
                    ? throwsA(isA<TimeoutException>())
                    : completion(isNull),
              );
              await tester.pump();
              final blocker = Completer<void>();
              final blocked = session.runQueuedExec(() => blocker.future);
              var nextRan = false;
              final next = session.runQueuedExec(() async {
                nextRan = true;
              });
              expect(
                pendingQueuedSshExecCountForTesting(session.connectionId),
                1,
              );
              for (var second = 0; second < (opens ? 11 : 21); second++) {
                if (opens && stdout.hasListener) {
                  stdout.add(
                    Uint8List.fromList(
                      utf8.encode(
                        '{"type":"window_list","id":"unrelated","windows":[]}\n',
                      ),
                    ),
                  );
                }
                await tester.pump(const Duration(seconds: 1));
              }
              expect(nextRan, isTrue);
              await result;
              await next;
              if (!opens) {
                opening.complete(channel);
                await tester.pump();
              } else {
                expect(stdout.hasListener, isFalse);
              }
              if (opens) {
                verify(channel.close).called(1);
              } else {
                verify(underlying.destroy).called(1);
              }
              verify(() => client.execute(any(), pty: any(named: 'pty')))
                  .called(1);
              blocker.complete();
              await blocked;
              stdout.close().ignore();
              await service.clearCache(session.connectionId);
            },
          );
        }
      }
    });

    group('RemoteMuxBackendPresentation', () {
      test('parses stable storage values', () {
        expect(
          RemoteMuxBackendPresentation.fromStorageValue('auto'),
          RemoteMuxBackend.auto,
        );
        expect(
          RemoteMuxBackendPresentation.fromStorageValue('monkey_mux'),
          RemoteMuxBackend.monkeyMux,
        );
        expect(
          RemoteMuxBackendPresentation.fromStorageValue('tmux'),
          RemoteMuxBackend.tmux,
        );
        expect(RemoteMuxBackendPresentation.fromStorageValue(''), isNull);
      });

      test('keeps tmux extra flags on tmux startup', () {
        expect(
          resolveRemoteMuxBackendForStartup(
            storedBackend: 'auto',
            tmuxExtraFlags: '-f ~/.tmux.conf',
          ),
          RemoteMuxBackend.tmux,
        );
        expect(
          resolveRemoteMuxBackendForStartup(
            storedBackend: 'auto',
            tmuxExtraFlags: '',
          ),
          RemoteMuxBackend.auto,
        );
      });
    });

    group('buildMonkeyMuxAttachCommand', () {
      for (final platform in ['darwin-arm64', 'darwin-amd64']) {
        test(
          'signed $platform attach follows current only while it holds the pinned build',
          () async {
            final home = await Directory.systemTemp.createTemp("mux 'home' ");
            addTearDown(() => home.delete(recursive: true));
            final root = '${home.path}/.monkeyssh/bin/monkeymux';
            final slot = "signed-0.1.312-${'a' * 64}";
            final pin = File('$root/$slot/$platform/monkeymux');
            final current = File('$root/current/$platform/monkeymux');
            await pin.parent.create(recursive: true);
            await current.parent.create(recursive: true);
            await pin.writeAsString(
              r'''
#!/bin/sh
set -eu
printf "%s\n" "$0" "$@"
if [ -n "${MONKEYMUX_ATTACH_LOCK:-}" ]; then
  test -d "/dev/fd/${MONKEYMUX_ATTACH_LOCK%%:*}"
  printf "%s\n" "${MONKEYMUX_ATTACH_LOCK#*:}"
fi
exit 17
'''
                  .trimLeft(),
            );
            expect((await Process.run('chmod', ['700', pin.path])).exitCode, 0);
            const launch = r"echo '$HOME' && echo $(whoami)";
            final command = buildMonkeyMuxAttachCommand(
              executablePath: pin.path,
              sessionName: "work'space",
              launchCommand: launch,
              serverUpdatePolicy: MonkeyMuxServerUpdatePolicy.never,
              existingOnly: true,
            );

            Future<void> expectAttach(File expected) async {
              final result = await Process.run('/bin/sh', ['-c', command]);
              expect(result.exitCode, 17, reason: result.stderr as String);
              expect(result.stderr, isEmpty);
              expect(
                result.stdout,
                [
                  expected.path,
                  'attach',
                  '--quiet',
                  '--existing',
                  '--update-policy',
                  'never',
                  '--command',
                  launch,
                  "work'space",
                  if (expected == current) slot,
                  '',
                ].join('\n'),
              );
            }

            Future<void> promote() async {
              await pin.copy(current.path);
            }

            // Reuse one prepared command across promotion, a same-version
            // rebuild (different bytes), a missing or linked default, the
            // hard link that helpers before 0.1.342 used, and rollback.
            await promote();
            await expectAttach(current);
            await current.writeAsString('# rebuild\n', mode: FileMode.append);
            await expectAttach(pin);
            await current.delete();
            await expectAttach(pin);
            final alias = await Link(current.path).create(pin.path);
            await expectAttach(pin);
            await alias.delete();
            final link = await Process.run('ln', [pin.path, current.path]);
            expect(link.exitCode, 0, reason: link.stderr as String);
            await expectAttach(current);
            await current.delete();
            await promote();
            await expectAttach(current);
          },
          skip: Platform.isWindows || !File('/bin/zsh').existsSync(),
        );
      }

      test(
        'offers both the current path and exact signed archive on a Mac',
        () {
          const root = '/Users/me/.monkeyssh/bin/monkeymux';
          final pin = "$root/signed-0.1.312-${'a' * 64}/darwin-arm64/monkeymux";
          final command = buildMonkeyMuxAttachCommand(
            executablePath: pin,
            sessionName: 'work',
          );
          expect(command, contains("'$pin'"));
          expect(command, contains("'$root/current/darwin-arm64/monkeymux'"));
          expect(command, endsWith("attach --quiet 'work'"));
        },
      );

      test('keeps older, preview, unmanaged, and Linux attaches direct', () {
        final signed = "signed-0.1.312-${'a' * 64}";
        for (final path in [
          '/home/me/.monkeyssh/bin/monkeymux/0.1.312/darwin-arm64/monkeymux',
          "/home/me/.monkeyssh/bin/monkeymux/signed-0.1.311-${'a' * 64}/darwin-arm64/monkeymux",
          '/opt/$signed/darwin-arm64/monkeymux',
          '/home/me/.monkeyssh/bin/monkeymux/$signed/linux-amd64/monkeymux',
        ]) {
          expect(
            buildMonkeyMuxAttachCommand(
              executablePath: path,
              sessionName: 'work',
            ),
            "'$path' attach --quiet 'work'",
          );
        }
      });

      test('delimits project names that look like helper flags', () {
        for (final name in ['-api', '--existing', '--']) {
          for (final windows in [false, true]) {
            final command = buildMonkeyMuxAttachCommand(
              executablePath: windows ? r'C:\mux.exe' : '/mux',
              sessionName: name,
              windows: windows,
            );
            expect(
              command,
              endsWith(
                windows
                    ? 'attach --quiet -- $name'
                    : "attach --quiet -- '$name'",
              ),
            );
          }
        }
      });

      test('passes the force reload policy to attach', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: '/home/me/.monkeyssh/bin/monkeymux',
          sessionName: 'work',
          serverUpdatePolicy: MonkeyMuxServerUpdatePolicy.force,
        );

        expect(
          command,
          "'/home/me/.monkeyssh/bin/monkeymux' attach --quiet "
          "--update-policy force 'work'",
        );
      });

      test('puts flags before the session and shell-quotes values', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: '/home/me/.monkeyssh/bin/monkey mux',
          sessionName: "work'space",
          clientId: 'app 7',
          clipViewport: true,
          workingDirectory: "~/src/it's app",
          windowName: 'Codex agent',
          launchCommand: "codex --model 'gpt-5.4'",
          serverUpdatePolicy: MonkeyMuxServerUpdatePolicy.never,
          startInYoloMode: true,
        );

        expect(
          command,
          "'/home/me/.monkeyssh/bin/monkey mux' attach --quiet "
          "--client-id 'app 7' --clip-viewport --update-policy never "
          r"--restore-yolo --cwd '~/src/it'\''s app' --name 'Codex agent' --command "
          r"'codex --model '\''gpt-5.4'\''' 'work'\''space'",
        );
      });

      test('passes terminal theme reports as base64 data', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: '/home/me/.monkeyssh/bin/monkeymux',
          sessionName: 'work',
          terminalThemeReports: '\x1b]11;rgb:0000/1111/2222\x1b\\',
        );

        expect(
          command,
          "'/home/me/.monkeyssh/bin/monkeymux' attach --quiet "
          '--theme-hint-base64 '
          'G10xMTtyZ2I6MDAwMC8xMTExLzIyMjIbXA== '
          "'work'",
        );
      });

      test('passes terminal capability reports as base64 data', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: '/home/me/.monkeyssh/bin/monkeymux',
          sessionName: 'work',
          terminalCapabilityReports: 'da1\x1f\x1b[?62;22c',
        );

        expect(
          command,
          "'/home/me/.monkeyssh/bin/monkeymux' attach --quiet "
          '--capability-hint-base64 '
          '${base64Encode(utf8.encode('da1\x1f\x1b[?62;22c'))} '
          "'work'",
        );
      });

      test('passes explicit viewport dimensions for raw SSH attach', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: r'C:\Users\me\monkeymux.exe',
          sessionName: 'work',
          terminalColumns: 69,
          terminalRows: 55,
          existingOnly: true,
          windows: true,
        );

        expect(command, contains('--width 69 --height 55'));
        expect(command, contains('--existing'));
        expect(command, endsWith(' work'));
      });

      test('escapes arguments for Windows argv parsing', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: r'C:\Program Files\mm\monkeymux.exe',
          sessionName: 'workspace',
          workingDirectory: r'C:\src\my app\',
          windowName: 'Codex agent',
          launchCommand: 'python -c "print(1)"',
          serverUpdatePolicy: MonkeyMuxServerUpdatePolicy.never,
          windows: true,
        );

        final script = decodeEncodedPowerShell(command);
        expect(
          script,
          contains(r"$i.FileName='C:\Program Files\mm\monkeymux.exe';"),
        );
        expect(
          script,
          contains(
            r"$i.Arguments='attach --quiet --update-policy never "
            r'--cwd "C:\src\my app\\" --name "Codex agent" '
            r'--command "python -c \"print(1)\"" workspace',
          ),
        );
        expect(script, contains(r'$p.WaitForExit();exit $p.ExitCode'));
      });

      test('protects Windows expansion characters without changing simple attaches', () {
        String build(String directory) => buildMonkeyMuxAttachCommand(
          executablePath: r'C:\Program Files\mm\monkeymux.exe',
          sessionName: 'work',
          workingDirectory: directory,
          windows: true,
        );
        expect(
          build(r'C:\R&D'),
          r'pushd;& "C:\Program Files\mm\monkeymux.exe" attach --quiet --cwd "C:\R&D" work',
        );
        for (final directory in [
          r'C:\src\my app\',
          r'C:\%TEMP%',
          r'C:\$HOME',
          r'C:\a`b',
        ]) {
          final script = decodeEncodedPowerShell(build(directory));
          expect(script, contains('ProcessStartInfo'));
          expect(script, contains(directory));
        }
      });

      test('leaves space-free Windows arguments unquoted', () {
        final command = buildMonkeyMuxAttachCommand(
          executablePath: r'C:\mm\monkeymux.exe',
          sessionName: 'work',
          windows: true,
        );

        expect(command, r'C:\mm\monkeymux.exe attach --quiet work');
      });

      test('quotes Windows arguments that hold shell syntax', () {
        String quoted(String directory) => buildMonkeyMuxAttachCommand(
          executablePath: r'C:\mm\monkeymux.exe',
          sessionName: 'work',
          workingDirectory: directory,
          windows: true,
        );

        // cmd.exe splits an unquoted C:\R&D at the ampersand and loses the
        // session name; PowerShell rejects it, and reads ; ( ) { } , ' @ # too.
        for (final character in "&|<>^();,'{}@#".split('')) {
          expect(
            quoted('C:\\R${character}D'),
            r'C:\mm\monkeymux.exe attach --quiet '
            '--cwd "C:\\R${character}D" work',
          );
        }
      });

      test('emits --orchestrator-mcp only when explicitly set', () {
        expect(
          buildMonkeyMuxAttachCommand(
            executablePath: '/usr/local/bin/monkeymux',
            sessionName: 'work',
            orchestratorMcp: false,
          ),
          contains('--orchestrator-mcp off'),
        );
        expect(
          buildMonkeyMuxAttachCommand(
            executablePath: '/usr/local/bin/monkeymux',
            sessionName: 'work',
            orchestratorMcp: true,
          ),
          contains('--orchestrator-mcp on'),
        );
        expect(
          buildMonkeyMuxAttachCommand(
            executablePath: '/usr/local/bin/monkeymux',
            sessionName: 'work',
          ),
          isNot(contains('--orchestrator-mcp')),
        );
        for (final (version, mode) in [
          ('0.1.321', 'off'),
          ('0.1.322', 'unverified'),
        ]) {
          expect(
            buildMonkeyMuxAttachCommand(
              executablePath: '/helper',
              sessionName: 'work',
              orchestratorMcp: false,
              orchestratorUnverified: true,
              helperVersion: version,
            ),
            contains('--orchestrator-mcp $mode'),
          );
        }
        expect(monkeyMuxVersionSupportsOrchestratorMcp(null), isFalse);
        expect(monkeyMuxVersionSupportsOrchestratorMcp('0.1.299'), isFalse);
        expect(monkeyMuxVersionSupportsOrchestratorMcp('0.1.300'), isTrue);
        expect(monkeyMuxVersionSupportsOrchestratorMcp('0.2.0'), isTrue);
      });

      test('uses a unique app client id for each SSH session', () {
        SshSession createSession() => SshSession(
          connectionId: 42,
          hostId: 1,
          client: MockSshClient(),
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'demo',
          ),
        );

        final first = createSession();
        final second = createSession();

        expect(first.monkeyMuxClientId, startsWith('monkeyssh-42-'));
        expect(second.monkeyMuxClientId, isNot(first.monkeyMuxClientId));
      });
    });

    group('MonkeyMuxServerStatus', () {
      test('detects version mismatches and shutdown capability', () {
        const status = MonkeyMuxServerStatus(
          version: '0.1.13',
          capabilities: {
            'window-list',
            'shutdown',
            'client-viewport-clipping',
            'inject-input-bracketed-paste',
          },
        );

        expect(status.supportsShutdown, isTrue);
        expect(status.hasNativeAcpWindows, isFalse);
        expect(status.nativeAcpWindowCount, 0);
        expect(status.supportsBracketedPasteControlInput, isTrue);
        expect(status.needsUpdate('0.1.13'), isFalse);
        expect(status.needsUpdate('0.1.14'), isTrue);
      });
    });

    group('MonkeyMuxImageReplayResult', () {
      test('retries only unserved ids after a transport failure', () {
        final result = MonkeyMuxImageReplayResult(
          served: const {7},
          retryableFailure: true,
        );

        expect(result.retryableUnserved(const {7, 8, 9}), {8, 9});
      });

      test('keeps explicitly non-retryable missing ids suppressed', () {
        final result = MonkeyMuxImageReplayResult(
          served: const {7},
          retryableFailure: false,
        );

        expect(result.retryableUnserved(const {7, 8, 9}), isEmpty);
      });

      test('acknowledged empty batch keeps requested ids retryable', () {
        final result = resolveMonkeyMuxImageReplayBatchForTesting(
          requested: const {7, 8},
          alreadyServed: const <int>{},
          acknowledged: true,
          responseImageIds: const <String>[],
        );

        expect(result.served, isEmpty);
        expect(result.retryableUnserved(const {7, 8}), {7, 8});
      });

      test('partial batch preserves served ids and retries the remainder', () {
        final result = resolveMonkeyMuxImageReplayBatchForTesting(
          requested: const {7, 8, 9},
          alreadyServed: const {7},
          acknowledged: true,
          responseImageIds: const ['8'],
        );

        expect(result.served, {7, 8});
        expect(result.retryableUnserved(const {7, 8, 9}), {9});
      });
    });

    group('MonkeyMux control responses', () {
      test('parse foreground attach state', () {
        final hasForegroundClient = parseMonkeyMuxHasForegroundClientForTesting(
          '{"type":"attach_state","status":"ok","hasForegroundClient":true}',
        );

        expect(hasForegroundClient, isTrue);
      });

      test('parses served image ids from replay acknowledgement', () {
        final response = parseMonkeyMuxImageReplayAckForTesting(
          '{"type":"images_replayed","status":"ok",'
          '"imagesAcknowledged":true,"imageIds":["17","23"]}',
        );

        expect(response?.acknowledged, isTrue);
        expect(response?.imageIds, ['17', '23']);
      });

      test('parses whether focus changed the primary client', () {
        expect(
          parseMonkeyMuxFocusChangedForTesting(
            '{"type":"client_focused","status":"ok","focusChanged":true}',
          ),
          isTrue,
        );
        expect(
          parseMonkeyMuxFocusChangedForTesting(
            '{"type":"client_focused","status":"ok"}',
          ),
          isFalse,
        );
      });

      test('gives slow commands and window launches longer deadlines', () {
        expect(
          monkeyMuxOneShotResponseTimeoutForTesting(const <String, Object?>{
            'type': 'run_command',
          }),
          const Duration(seconds: 25),
        );
        expect(
          monkeyMuxOneShotResponseTimeoutForTesting(const <String, Object?>{
            'type': 'promote_window_to_acp',
          }),
          const Duration(seconds: 25),
        );
        expect(
          monkeyMuxOneShotResponseTimeoutForTesting(const <String, Object?>{
            'type': 'demote_acp_window_to_terminal',
          }),
          const Duration(seconds: 25),
        );
      });
    });

    group('parseMonkeyMuxWindowSnapshotForTesting', () {
      test('ignores legacy Gemini agent metadata from older helpers', () {
        for (final name in ['Gemini CLI', 'Codex']) {
          final window = parseMonkeyMuxWindowSnapshotForTesting({
            'id': '@1',
            'index': 0,
            'name': name,
            'active': true,
            'currentCommand': 'node',
            'agentTool': 'gemini',
            'agentSessionId': 'legacy-gemini-session',
            'agentSessionIdentityExact': true,
          });
          expect(window, isNotNull);
          expect(window!.agentTool, isNull);
          expect(window.activeAgentSessionId, isNull);
          expect(window.activeAgentSessionConfidence, isNull);
          expect(window.foregroundAgentTool, isNull);
          expect(window.hasUnsupportedAgentTool, isTrue);
          expect(
            window.copyWith(currentCommand: 'copilot').foregroundAgentTool,
            AgentLaunchTool.copilotCli,
          );
        }
      });

      test(
        'confirmed plain shells do not regain identity from their names',
        () {
          for (final storedTool in [null, '']) {
            final window = parseMonkeyMuxWindowSnapshotForTesting({
              'id': '@1',
              'index': 0,
              'name': 'Codex',
              'paneTitle': 'Claude Code',
              'currentCommand': 'zsh',
              'agentTool': storedTool,
              'agentToolConfirmed': true,
              'agentSessionId': 'stale-session',
              'agentSessionIdentityExact': true,
            })!;
            expect(window.foregroundAgentTool, isNull);
            expect(window.activeAgentSessionId, isNull);
            expect(window.agentSessionId, isNull);
            expect(window.activeAgentSessionConfidence, isNull);
            expect(
              window.copyWith(currentCommand: 'copilot').foregroundAgentTool,
              AgentLaunchTool.copilotCli,
            );
          }
        },
      );

      test('maps helper agentTool metadata onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Cursor Agent',
          'active': true,
          'currentCommand': 'node',
          'panePid': 1234,
          'agentTool': 'cursor-agent',
        });

        expect(window, isNotNull);
        expect(window!.foregroundAgentTool, AgentLaunchTool.cursorAgent);
      });

      test('renames native windows that kept the old Claude label', () {
        TmuxWindow? parse(String providerId) =>
            parseMonkeyMuxWindowSnapshotForTesting({
              'id': '@7',
              'index': 6,
              'name': 'Claude Agent · Work',
              'paneTitle': 'Claude Agent',
              'nativeAcpBridgeId': '0123456789abcdef0123456789abcdef',
              'nativeAcpProviderId': providerId,
            });

        final window = parse('builtin:claude-agent-acp')!;
        expect(window.name, 'Claude Code · Work');
        expect(window.paneTitle, 'Claude Code');
        expect(parse('custom:mine')!.name, 'Claude Agent · Work');
      });

      test('maps server-owned native ACP identity onto real windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@7',
          'index': 6,
          'name': 'Pi',
          'active': true,
          'currentPath': '/home/demo/project',
          'nativeAcpBridgeId': '0123456789abcdef0123456789abcdef',
          'nativeAcpPreviousBridgeIds': [
            'fedcba9876543210fedcba9876543210',
            'not-a-bridge',
            7,
          ],
          'nativeAcpProviderId': 'builtin:pi-acp',
          'nativeAcpSessionId': 'sess-pi-7',
        });

        expect(window, isNotNull);
        expect(window!.isNativeAcp, isTrue);
        expect(window.nativeAcpPreviousBridgeIds, [
          'fedcba9876543210fedcba9876543210',
        ]);
        expect(
          window.copyWith(isActive: false).nativeAcpPreviousBridgeIds,
          window.nativeAcpPreviousBridgeIds,
        );
        expect(
          window.hasNativeAcpBridge('fedcba9876543210fedcba9876543210'),
          isTrue,
        );
        expect(window.nativeAcpBridgeId, '0123456789abcdef0123456789abcdef');
        expect(window.nativeAcpProviderId, 'builtin:pi-acp');
        expect(window.nativeAcpSessionId, 'sess-pi-7');
        expect(window.copyWith(isActive: false).isNativeAcp, isTrue);
        expect(
          window.copyWith(isActive: false).nativeAcpSessionId,
          'sess-pi-7',
        );
      });

      test('titles Pi windows with the helper session label', () {
        final terminal = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@2',
          'index': 2,
          'name': 'pi',
          'currentCommand': 'pi',
          'currentPath': '/home/demo/MonkeySSH',
          'paneTitle': 'π - MonkeySSH',
          'agentTool': 'pi',
          'agentSessionId': '01a0f99d-45d8-7081-bc62-85d421c8caeb',
          'agentSessionIdentityExact': true,
          'agentSessionTitle': 'Fix the window bar',
        })!;
        expect(terminal.agentSessionTitle, 'Fix the window bar');
        expect(terminal.displayTitle, 'Fix the window bar');
        expect(terminal.handleTitle, 'Fix the window bar');
        expect(terminal.secondaryTitle, 'Pi');

        final native = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@4',
          'index': 4,
          'name': 'Pi',
          'paneTitle': 'Pi',
          'agentTool': 'pi',
          'nativeAcpBridgeId': '0123456789abcdef0123456789abcdef',
          'nativeAcpProviderId': 'builtin:pi-acp',
          'agentSessionTitle': 'Give me a list of image files',
        })!;
        expect(native.displayTitle, 'Give me a list of image files');

        final unsupported = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@5',
          'index': 5,
          'name': 'Gemini CLI',
          'agentTool': 'gemini',
          'agentSessionTitle': 'stale title',
        })!;
        expect(unsupported.agentSessionTitle, isNull);
      });

      test('maps exact live Cursor session metadata onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@2',
          'index': 1,
          'name': 'Cursor Agent',
          'active': true,
          'currentCommand': 'cursor-agent',
          'panePid': 4321,
          'agentTool': 'cursor-agent',
          'agentSessionId': 'cursor-chat-id',
          'agentSessionIdentityExact': true,
        });

        expect(window, isNotNull);
        expect(window!.foregroundAgentTool, AgentLaunchTool.cursorAgent);
        expect(window.activeAgentSessionId, 'cursor-chat-id');
        expect(
          window.activeAgentSessionConfidence,
          AgentSessionConfidence.high,
        );
      });

      test('maps helper terminal progress metadata onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Build',
          'active': false,
          'terminalProgress': {'state': 2, 'percentage': 63},
        });

        expect(window, isNotNull);
        expect(
          window!.terminalProgress,
          const TerminalProgress(
            state: TerminalProgressState.error,
            percentage: 63,
          ),
        );
      });

      test(
        'task reports survive copies and clear on the next full snapshot',
        () {
          TmuxWindow parse(String? status) =>
              parseMonkeyMuxWindowSnapshotForTesting({
                'id': '@2',
                'index': 1,
                'name': 'agent',
                'active': false,
                'taskStatus': ?status,
                if (status == 'settled') 'settledAtEpochSeconds': 123,
              })!;
          final settled = parse('settled');
          expect(settled.taskStatus, MuxTaskStatus.settled);
          expect(settled.settledAtEpochSeconds, 123);
          expect(
            settled.copyWith(isActive: true).taskStatus,
            MuxTaskStatus.settled,
          );
          expect(parse('in_progress').taskStatus, MuxTaskStatus.inProgress);
          expect(parse('watching').taskStatus, MuxTaskStatus.watching);
          expect(parse('needs_input').taskStatus, MuxTaskStatus.needsInput);
          expect(parse('later'), parse(null));
          expect(parse('watching'), isNot(parse(null)));
          final updated = applyTmuxWindowChangeEvent([
            settled,
          ], TmuxWindowSnapshotEvent(parse(null)));
          expect(updated.single.taskStatus, isNull);
          expect(updated.single.settledAtEpochSeconds, isNull);
        },
      );

      test('maps helper program status onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'claude',
          'active': false,
          'programStatus': {
            'state': 'blocked',
            'kind': 'permission',
            'app': 'claude-code',
            'msg': 'approve Bash: touch probe2.txt',
          },
        });

        expect(
          window!.programStatus,
          const TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            kind: TerminalProgramBlockedKind.permission,
            app: 'claude-code',
            message: 'approve Bash: touch probe2.txt',
          ),
        );
        expect(window.statusLabel, 'approval');
        expect(window.programStatusReporter, isFalse);
      });

      test('maps a program status reporter without a status', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@3',
          'index': 2,
          'name': 'claude',
          'active': false,
          'programStatusReporter': true,
        });

        expect(window!.programStatus, isNull);
        expect(window.programStatusReporter, isTrue);
        expect(window.statusLabel, 'no status');
      });

      test('ignores invalid helper terminal progress metadata', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Build',
          'active': false,
          'terminalProgress': {'state': 1, 'percentage': 101},
        });

        expect(window, isNotNull);
        expect(window!.terminalProgress, isNull);
      });

      test('maps helper terminal mouse mode metadata onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Mouse app',
          'active': true,
          'terminalReportsMouseWheel': true,
          'terminalMouseReportSgr': true,
          'terminalBracketedPasteMode': true,
        });

        expect(window, isNotNull);
        expect(window!.terminalReportsMouseWheel, isTrue);
        expect(window.terminalMouseReportSgr, isTrue);
        expect(window.terminalBracketedPasteMode, isTrue);
      });

      test('maps helper private mode metadata onto tmux windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Mouse app',
          'active': true,
          'privateModes': {'1002': true, '1006': true, '2004': true},
        });

        expect(window, isNotNull);
        expect(window!.terminalReportsMouseWheel, isTrue);
        expect(window.terminalMouseReportSgr, isTrue);
        expect(window.terminalBracketedPasteMode, isTrue);
      });

      test(
        'leaves bracketed paste mode unknown when helper omits mode metadata',
        () {
          final window = parseMonkeyMuxWindowSnapshotForTesting({
            'id': '@1',
            'index': 0,
            'name': 'Shell',
            'active': true,
          });

          expect(window, isNotNull);
          expect(window!.terminalBracketedPasteMode, isNull);
        },
      );

      test('maps kitty paste events mode 5522 from private modes', () {
        Map<String, Object?> snapshot(Map<String, bool>? modes) => {
          'id': '@1',
          'index': 0,
          'name': 'Editor',
          'active': true,
          'privateModes': ?modes,
        };

        expect(
          parseMonkeyMuxWindowSnapshotForTesting(snapshot({'5522': true}))!
              .terminalKittyPasteEventsMode,
          isTrue,
        );
        expect(
          parseMonkeyMuxWindowSnapshotForTesting(snapshot({'5522': false}))!
              .terminalKittyPasteEventsMode,
          isFalse,
        );
        expect(
          parseMonkeyMuxWindowSnapshotForTesting(snapshot(null))!
              .terminalKittyPasteEventsMode,
          isNull,
        );
      });

      test('uses explicit helper bracketed paste mode when present', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@1',
          'index': 0,
          'name': 'Shell',
          'active': true,
          'terminalBracketedPasteMode': false,
          'privateModes': {'2004': true},
        });

        expect(window, isNotNull);
        expect(window!.terminalBracketedPasteMode, isFalse);
      });

      test('surfaces the alert flag so prompts trigger push notifications', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@2',
          'index': 1,
          'name': 'Claude Code',
          'active': false,
          'currentCommand': 'claude',
          'panePid': 4321,
          'flags': '#',
          'bellSeq': 2,
        });

        expect(window, isNotNull);
        expect(window!.bellSequence, 2);
        expect(window.flags, '#');
        expect(window.hasAlert, isTrue);
      });

      test('leaves windows without an alert flag un-alerted', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@3',
          'index': 2,
          'name': 'shell',
          'active': false,
          'currentCommand': 'zsh',
        });

        expect(window, isNotNull);
        expect(window!.hasAlert, isFalse);
      });

      test('maps server-forwarded background notifications onto windows', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@2',
          'index': 1,
          'name': 'Claude Code',
          'active': false,
          'notifications': [
            {
              'seq': 4,
              // Base64 of `99;i=n1:d=1;Build finished`.
              'payload': 'OTk7aT1uMTpkPTE7QnVpbGQgZmluaXNoZWQ=',
            },
            {
              'seq': 5,
              // Base64 of `777;notify;Title;Body`.
              'payload': 'Nzc3O25vdGlmeTtUaXRsZTtCb2R5',
            },
          ],
        });

        expect(window, isNotNull);
        expect(window!.pendingNotifications, const [
          MuxWindowNotification(seq: 4, payload: '99;i=n1:d=1;Build finished'),
          MuxWindowNotification(seq: 5, payload: '777;notify;Title;Body'),
        ]);
      });

      test(
        'ignores malformed forwarded notifications without dropping windows',
        () {
          final window = parseMonkeyMuxWindowSnapshotForTesting({
            'id': '@2',
            'index': 1,
            'name': 'Claude Code',
            'active': false,
            'notifications': [
              {'seq': 0, 'payload': 'OTk7ZG9uZQ=='},
              {'seq': 1, 'payload': 'not-base64!!'},
              {'seq': 2},
              'not-a-map',
              {
                'seq': 3,
                'payload': base64Encode(utf8.encode('9;Build finished')),
              },
            ],
          });

          expect(window, isNotNull);
          expect(window!.pendingNotifications, const [
            MuxWindowNotification(seq: 3, payload: '9;Build finished'),
          ]);
        },
      );

      test('leaves pending notifications empty when the server omits them', () {
        final window = parseMonkeyMuxWindowSnapshotForTesting({
          'id': '@3',
          'index': 2,
          'name': 'shell',
          'active': false,
          'currentCommand': 'zsh',
        });

        expect(window, isNotNull);
        expect(window!.pendingNotifications, isEmpty);
      });
    });

    group('MonkeyMux agent metadata', () {
      test(
        'Pi provider updates survive enrichment and clear on old snapshots',
        () {
          const snapshot = {
            'index': 0,
            'id': '@1',
            'name': 'Pi',
            'active': true,
            'currentCommand': 'pi',
            'agentTool': 'pi',
            'agentSessionId': 'session-id',
            'agentSessionIdentityExact': true,
          };
          TmuxWindow parse(String? provider) =>
              parseMonkeyMuxWindowSnapshotForTesting({
                ...snapshot,
                'agentModelProvider': ?provider,
              })!;
          final initial = parse('openai-codex')
              .copyWith(agentSessionTitle: 'Task');
          expect(initial.agentModelProvider, 'openai-codex');
          expect(
            initial,
            isNot(parse('anthropic').copyWith(agentSessionTitle: 'Task')),
          );
          var windows = [initial];
          for (final provider in ['anthropic', null]) {
            windows = applyTmuxWindowChangeEvent(
              windows,
              TmuxWindowSnapshotEvent(parse(provider)),
            );
            expect(windows.single.agentSessionTitle, 'Task');
            expect(windows.single.agentModelProvider, provider);
          }
          // Supported non-Pi agents preserve agentModelProvider; downstream
          // usage rings decide whether to scope by it. Unsupported agents drop
          // all agent metadata including agentModelProvider.
          expect(
            parseMonkeyMuxWindowSnapshotForTesting({
              ...snapshot,
              'agentTool': 'codex',
              'agentModelProvider': 'openai-codex',
            })!.agentModelProvider,
            'openai-codex',
          );
          expect(
            parseMonkeyMuxWindowSnapshotForTesting({
              ...snapshot,
              'agentTool': 'claude',
              'agentModelProvider': 'anthropic',
            })!.agentModelProvider,
            'anthropic',
          );
          expect(
            parseMonkeyMuxWindowSnapshotForTesting({
              ...snapshot,
              'agentTool': 'gemini',
              'agentModelProvider': 'google',
            })!.agentModelProvider,
            isNull,
          );
          for (final (wireId, expectedTool) in const [
            ('grok', AgentLaunchTool.grokBuild),
            ('muse', AgentLaunchTool.museCode),
            ('hermes', AgentLaunchTool.hermes),
            ('openclaw', AgentLaunchTool.openclaw),
            ('cursor-agent', AgentLaunchTool.cursorAgent),
          ]) {
            expect(
              parseMonkeyMuxWindowSnapshotForTesting({
                ...snapshot,
                'name': 'shell',
                'currentCommand': 'zsh',
                'agentTool': wireId,
              })!.foregroundAgentTool,
              expectedTool,
            );
          }
        },
      );

      for (final fullList in [false, true]) {
        test('Codex title survives repeated helper updates, list=$fullList', () {
          const sep = tmuxWindowFieldSeparator;
          const snapshot = {
            'index': 3,
            'id': '@7',
            'panePid': 42,
            'name': 'codex',
            'active': true,
            'currentCommand': 'codex',
            'currentPath': '/work/MonkeySSH',
            'paneTitle': 'Show agent usage limits | MonkeySSH',
            'agentTool': 'codex',
            'agentSessionId': 'codex-session',
            'agentSessionIdentityExact': true,
          };
          final window = parseMonkeyMuxWindowSnapshotForTesting(snapshot)!;
          var windows = [window];
          for (var refresh = 0; refresh < 3; refresh++) {
            windows = applyMonkeyMuxAgentMetadataForTesting(
              windows,
              'codex${sep}codex-session${sep}501${sep}42${sep}high${sep}Show agent usage limits\n',
            );
            final title = windows.single.displayTitle;
            final subtitle = windows.single.secondaryTitle;
            final handle = windows.single.handleTitle;
            expect(title, 'Show agent usage limits');
            expect(subtitle, contains('MonkeySSH'));

            final updated = parseMonkeyMuxWindowSnapshotForTesting({
              ...snapshot,
              'flags': '#',
              'lastActivityEpochSeconds': refresh + 1,
            })!;
            windows = applyTmuxWindowChangeEvent(
              windows,
              fullList
                  ? TmuxWindowListEvent([updated])
                  : TmuxWindowSnapshotEvent(updated),
            );
            expect(windows.single.displayTitle, title);
            expect(windows.single.secondaryTitle, subtitle);
            expect(windows.single.handleTitle, handle);
            expect(windows.single.activeAgentSessionId, 'codex-session');
            expect(windows.single.hasAlert, isTrue);
            expect(windows.single.lastActivityEpochSeconds, refresh + 1);
          }
        });
      }

      test('refreshes metadata for every supported agent pane', () {
        const windows = [
          TmuxWindow(
            index: 0,
            name: 'Codex',
            isActive: true,
            currentCommand: 'codex',
            panePid: 42,
          ),
          TmuxWindow(
            index: 1,
            name: 'shell',
            isActive: false,
            currentCommand: 'zsh',
            panePid: 43,
          ),
        ];

        expect(shouldRefreshMonkeyMuxAgentMetadataForTesting(windows), isTrue);
        expect(
          shouldRefreshMonkeyMuxAgentMetadataForTesting(const [
            TmuxWindow(
              index: 1,
              name: 'shell',
              isActive: false,
              currentCommand: 'zsh',
              panePid: 43,
            ),
          ]),
          isFalse,
        );
        // The server already bound this pane to an exact session file, so the
        // ps/lsof probe has nothing to add.
        expect(
          shouldRefreshMonkeyMuxAgentMetadataForTesting([
            windows.first.copyWith(
              activeAgentSessionId: 'codex-session',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
            ),
          ]),
          isFalse,
        );
        // The probe cannot identify a Pi session, so a Pi pane alone must not
        // keep it running.
        expect(
          shouldRefreshMonkeyMuxAgentMetadataForTesting(const [
            TmuxWindow(
              index: 2,
              name: 'Pi',
              isActive: true,
              currentCommand: 'pi',
              panePid: 44,
            ),
          ]),
          isFalse,
        );
      });

      test('applies all-agent metadata with confidence to matching panes', () {
        const sep = tmuxWindowFieldSeparator;
        const windows = [
          TmuxWindow(
            index: 0,
            name: 'Codex',
            isActive: true,
            currentCommand: 'codex',
            panePid: 42,
          ),
          TmuxWindow(
            index: 1,
            name: 'Cursor',
            isActive: false,
            currentCommand: 'cursor-agent',
            panePid: 43,
          ),
        ];

        final enriched = applyMonkeyMuxAgentMetadataForTesting(
          windows,
          'codex${sep}codex-session${sep}501${sep}42${sep}medium$sep\n'
          'cursor-agent${sep}cursor-agent-session${sep}502${sep}43${sep}medium${sep}Cursor title\n',
        );

        expect(enriched[0].activeAgentSessionId, 'codex-session');
        expect(
          enriched[0].activeAgentSessionConfidence,
          AgentSessionConfidence.medium,
        );
        expect(enriched[1].activeAgentSessionId, 'cursor-agent-session');
        expect(enriched[1].agentSessionTitle, 'Cursor title');
        expect(
          enriched[1].activeAgentSessionConfidence,
          AgentSessionConfidence.medium,
        );
      });

      for (final (name, oldId, oldTitle, output, id, title, displayTitle) in [
        (
          'live title',
          null,
          null,
          'copilot\x1fsession-1\x1f501\x1f42\x1fmedium\x1fImplement MonkeyMux refresh\n',
          'session-1',
          'Implement MonkeyMux refresh',
          'Implement MonkeyMux refresh',
        ),
        (
          'absent metadata',
          'stale-session',
          'Stale Copilot session',
          '',
          'stale-session',
          'Stale Copilot session',
          'Stale Copilot session',
        ),
        (
          'server-exact identity outranks a probe guess',
          'session-a',
          'Task A',
          'copilot\x1fsession-b\x1f501\x1f42\x1fmedium\x1f\n',
          'session-a',
          'Task A',
          'Task A',
        ),
      ]) {
        test('Copilot metadata: $name', () {
          final original = [
            TmuxWindow(
              index: 1,
              id: '@7',
              panePid: 42,
              name: 'Copilot CLI',
              isActive: true,
              currentCommand: 'copilot',
              paneTitle: 'Copilot CLI',
              activeAgentSessionId: oldId,
              agentSessionTitle: oldTitle,
              activeAgentSessionConfidence: name.startsWith('server-exact')
                  ? AgentSessionConfidence.high
                  : null,
            ),
          ];
          final windows = applyMonkeyMuxAgentMetadataForTesting(
            original,
            output,
          );
          expect(windows.single.activeAgentSessionId, id);
          expect(windows.single.agentSessionTitle, title);
          expect(windows.single.displayTitle, displayTitle);
          if (output.isEmpty || name.startsWith('server-exact')) {
            expect(windows, same(original));
          }
        });
      }

      test(
        'a high-confidence probe result still updates an exact identity',
        () {
          final original = [
            const TmuxWindow(
              index: 1,
              id: '@7',
              panePid: 42,
              name: 'Copilot CLI',
              isActive: true,
              currentCommand: 'copilot',
              activeAgentSessionId: 'session-a',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
            ),
          ];
          final windows = applyMonkeyMuxAgentMetadataForTesting(
            original,
            'copilot\x1fsession-b\x1f501\x1f42\x1fhigh\x1fTask B\n',
          );
          expect(windows.single.activeAgentSessionId, 'session-b');
          expect(windows.single.agentSessionTitle, 'Task B');
        },
      );
    });

    group('MonkeyMux input injection', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      for (final missing in [true, false]) {
        test(
          'a one-shot EOF only identifies a missing workspace on explicit confirmation ($missing)',
          () async {
            final client = MockSshClient();
            final installer = _MockMonkeyMuxInstaller();
            final session = _buildSession(client, connectionId: 891);
            final control = _buildOutputSession('', exitCode: 1);
            when(
              () => installer.ensureInstalled(
                session,
                priority: SshExecPriority.normal,
              ),
            ).thenAnswer((_) async => _fakeInstallation);
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer((_) async => control);
            when(() => control.stderr).thenAnswer(
              (_) => Stream.value(
                utf8.encode(
                  missing ? _missingWorkspaceMessage() : 'transport dropped',
                ),
              ),
            );
            final service = MonkeyMuxService(installer: installer);
            addTearDown(() => service.clearCache(session.connectionId));
            await expectLater(
              service.refreshWindows(session, 'work'),
              throwsA(
                missing
                    ? isA<MonkeyMuxSessionMissingException>()
                    : isA<MonkeyMuxInstallException>().having(
                        (error) => error is MonkeyMuxSessionMissingException,
                        'missing',
                        isFalse,
                      ),
              ),
            );
            expect(await service.isWorkspaceMissing(session, 'work'), missing);
          },
        );
      }

      test('caches bracketed input support from a one-shot hello', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 898);
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);

        when(
          () => installer.ensureInstalled(
            session,
            priority: SshExecPriority.normal,
          ),
        ).thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controlSession);
        when(() => controlSession.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          final hello = jsonEncode({
            'type': 'hello',
            'status': 'ok',
            'serverId': 'cold-daemon',
            'version': '0.1.151',
            'capabilities': ['inject-input-bracketed-paste'],
          });
          final response = jsonEncode({
            'id': request['id'],
            'type': 'window_list',
            'status': 'ok',
            'windows': const <Object?>[],
          });
          scheduleMicrotask(
            () => stdoutController.add(
              Uint8List.fromList(utf8.encode('$hello\n$response\n')),
            ),
          );
        });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        expect(
          service.supportsBracketedPasteControlInput(session, 'work'),
          isFalse,
        );

        expect(await service.refreshWindows(session, 'work'), isEmpty);
        expect(service.windowServerId(session, 'work'), 'cold-daemon');
        expect(
          service.supportsBracketedPasteControlInput(session, 'work'),
          isTrue,
        );

        await service.resetServerRuntime(898, 'work');
        expect(
          service.supportsBracketedPasteControlInput(session, 'work'),
          isFalse,
        );
        verifyNever(() => installer.clearCache(898));

        await stdoutController.close();
        await service.clearCache(898);
        verify(() => installer.clearCache(898)).called(1);
      });

      for (final clearConnection in [false, true]) {
        test(
          'late window list cannot refill cache after clear=$clearConnection',
          () async {
            final client = MockSshClient();
            final installer = _MockMonkeyMuxInstaller();
            final session = _buildSession(client, connectionId: 896);
            final pending = Completer<SSHSession>();
            final oldOutput = StreamController<Uint8List>();
            final newOutput = StreamController<Uint8List>();
            final finalOutput = StreamController<Uint8List>();
            final oldControl = _buildRespondingControlSession(
              oldOutput,
              window: {
                ..._fakeWindowJson,
                'name': 'Old helper',
                'agentSessionId': 'old-session',
              },
            );
            final newControl = _buildRespondingControlSession(
              newOutput,
              window: {
                ..._fakeWindowJson,
                'name': 'Replacement helper',
                'agentSessionId': 'new-session',
              },
            );
            final finalControl = _buildRespondingControlSession(
              finalOutput,
              window: {..._fakeWindowJson, 'name': 'Replacement helper'},
            );
            when(
              () => installer.ensureInstalled(
                session,
                priority: SshExecPriority.normal,
              ),
            ).thenAnswer((_) async => _fakeInstallation);
            var opens = 0;
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer(
                  (_) => switch (opens++) {
                    0 => pending.future,
                    1 => Future.value(newControl),
                    _ => Future.value(finalControl),
                  },
                );
            final service = MonkeyMuxService(
              installer: installer,
              agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            );
            addTearDown(() async {
              await service.clearCache(896);
              await oldOutput.close();
              await newOutput.close();
              await finalOutput.close();
            });
            final old = service.listWindows(session, 'work');
            await untilCalled(
              () => client.execute(any(), pty: any(named: 'pty')),
            );
            if (clearConnection) {
              await service.clearCache(896);
            } else {
              await service.resetServerRuntime(896, 'work');
            }
            expect(
              (await service.listWindows(session, 'work')).single.name,
              'Replacement helper',
            );
            pending.complete(oldControl);
            expect((await old).single.name, 'Old helper');
            final after = (await service.listWindows(session, 'work')).single;
            expect(after.name, 'Replacement helper');
            expect(after.activeAgentSessionId, 'new-session');
            expect(opens, 3);
          },
        );
      }

      test('replacement probe reads the new hello and attach together', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 8991);
        final oldOutput = StreamController<Uint8List>();
        final oldControl = _buildRespondingControlSession(
          oldOutput,
          window: _fakeWindowJson,
        );
        oldOutput.add(
          Uint8List.fromList(
            utf8.encode('{"type":"hello","status":"ok","version":"0.1.13"}\n'),
          ),
        );
        final newOutput = StreamController<Uint8List>();
        final newControl = _buildSilentControlSession(newOutput);
        when(() => newControl.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          expect(request['type'], 'query_attach_state');
          expect(request['clientId'], session.monkeyMuxClientId);
          final response = jsonEncode({
            'id': request['id'],
            'type': 'attach_state',
            'status': 'ok',
            'hasForegroundClient': true,
          });
          newOutput.add(
            Uint8List.fromList(
              utf8.encode(
                '{"type":"hello","status":"ok","version":"0.1.14"}\n$response\n',
              ),
            ),
          );
        });
        for (final priority in [SshExecPriority.low, SshExecPriority.normal]) {
          when(() => installer.ensureInstalled(session, priority: priority))
              .thenAnswer((_) async => _fakeInstallation);
        }
        var opens = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => opens++ == 0 ? oldControl : newControl);
        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        final subscription = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        addTearDown(() async {
          await subscription.cancel();
          await service.clearCache(session.connectionId);
          await oldOutput.close();
          await newOutput.close();
        });
        await service.listWindows(session, 'work');
        expect(await service.detectedVersion(session, 'work'), '0.1.13');
        expect(await service.probeServerReplacement(session, 'work'), (
          version: '0.1.14',
          hasForegroundClient: true,
        ));
        expect(opens, 2);
      });

      test('attach probe moves a watcher off a replaced helper', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 8992);
        final outputs = <StreamController<Uint8List>>[];
        SSHSession connect({required String serverId, required bool attached}) {
          final output = StreamController<Uint8List>();
          outputs.add(output);
          return _buildAttachStateControlSession(
            output,
            version: '0.1.14',
            serverId: serverId,
            attached: attached,
          );
        }

        // The outgoing helper keeps answering its watcher; the public socket
        // and every later connection belong to the replacement. A reload
        // replaces a helper with one of the same version, so only the server
        // ID tells them apart.
        final controls = [
          connect(serverId: 'outgoing', attached: false),
          connect(serverId: 'replacement', attached: true),
          connect(serverId: 'replacement', attached: true),
        ];
        for (final priority in [SshExecPriority.low, SshExecPriority.normal]) {
          when(() => installer.ensureInstalled(session, priority: priority))
              .thenAnswer((_) async => _fakeInstallation);
        }
        var opens = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controls[opens++]);
        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        final subscription = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        addTearDown(() async {
          await subscription.cancel();
          await service.clearCache(session.connectionId);
          for (final output in outputs) {
            await output.close();
          }
        });
        await service.listWindows(session, 'work');

        expect(
          await service.hasForegroundClientOrThrow(session, 'work'),
          isTrue,
        );
        expect(opens, 3);
        expect(
          await service.hasForegroundClientOrThrow(session, 'work'),
          isTrue,
        );
        expect(opens, 3);
      });

      test(
        'attach probe trusts a confirmed detach while it is recent',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 8993);
          final outputs = <StreamController<Uint8List>>[];
          for (final priority in [
            SshExecPriority.low,
            SshExecPriority.normal,
          ]) {
            when(() => installer.ensureInstalled(session, priority: priority))
                .thenAnswer((_) async => _fakeInstallation);
          }
          var opens = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async {
                opens++;
                final output = StreamController<Uint8List>();
                outputs.add(output);
                return _buildAttachStateControlSession(
                  output,
                  version: '0.1.14',
                  serverId: 'same',
                  attached: false,
                );
              });
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          );
          final subscription = service
              .watchWindowChanges(session, 'work')
              .listen((_) {});
          addTearDown(() async {
            await subscription.cancel();
            await service.clearCache(session.connectionId);
            for (final output in outputs) {
              await output.close();
            }
          });
          await service.listWindows(session, 'work');

          expect(
            await service.hasForegroundClientOrThrow(session, 'work'),
            isFalse,
          );
          expect(opens, 2);
          expect(
            await service.hasForegroundClientOrThrow(session, 'work'),
            isFalse,
          );
          expect(opens, 2);
        },
      );

      test(
        'attach probe rechecks a detach confirmed before a takeover',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 8994);
          final outputs = <StreamController<Uint8List>>[];
          SSHSession connect({
            required String version,
            required bool attached,
          }) {
            final output = StreamController<Uint8List>();
            outputs.add(output);
            return _buildAttachStateControlSession(
              output,
              version: version,
              attached: attached,
            );
          }

          // The first fresh connection still reaches the outgoing helper; the
          // socket moves to the replacement after it.
          final controls = [
            connect(version: '0.1.13', attached: false),
            connect(version: '0.1.13', attached: false),
            connect(version: '0.1.14', attached: true),
            connect(version: '0.1.14', attached: true),
          ];
          for (final priority in [
            SshExecPriority.low,
            SshExecPriority.normal,
          ]) {
            when(() => installer.ensureInstalled(session, priority: priority))
                .thenAnswer((_) async => _fakeInstallation);
          }
          var opens = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controls[opens++]);
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            attachProbeConfirmationValidity: Duration.zero,
          );
          final subscription = service
              .watchWindowChanges(session, 'work')
              .listen((_) {});
          addTearDown(() async {
            await subscription.cancel();
            await service.clearCache(session.connectionId);
            for (final output in outputs) {
              await output.close();
            }
          });
          await service.listWindows(session, 'work');

          expect(
            await service.hasForegroundClientOrThrow(session, 'work'),
            isFalse,
          );
          expect(opens, 2);
          expect(
            await service.hasForegroundClientOrThrow(session, 'work'),
            isTrue,
          );
          expect(opens, 4);
        },
      );

      test(
        'attach probe does not report a detach it could not verify',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 8995);
          final output = StreamController<Uint8List>();
          final watcher = _buildAttachStateControlSession(
            output,
            version: '0.1.13',
            attached: false,
          );
          for (final priority in [
            SshExecPriority.low,
            SshExecPriority.normal,
          ]) {
            when(() => installer.ensureInstalled(session, priority: priority))
                .thenAnswer((_) async => _fakeInstallation);
          }
          var opens = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async {
                if (opens++ == 0) return watcher;
                throw StateError('socket is moving');
              });
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          );
          final subscription = service
              .watchWindowChanges(session, 'work')
              .listen((_) {});
          addTearDown(() async {
            await subscription.cancel();
            await service.clearCache(session.connectionId);
            await output.close();
          });
          await service.listWindows(session, 'work');

          await expectLater(
            service.hasForegroundClientOrThrow(session, 'work'),
            throwsStateError,
          );
          await expectLater(
            service.hasForegroundClientOrThrow(session, 'work'),
            throwsStateError,
          );
          expect(opens, 3);
        },
      );

      test('recycles a watcher without closing existing consumers', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 897);
        final oldOutput = StreamController<Uint8List>();
        final newOutput = StreamController<Uint8List>();
        final oldControl = _buildRespondingControlSession(
          oldOutput,
          window: {..._fakeWindowJson, 'name': 'Old helper'},
        );
        final newControl = _buildRespondingControlSession(
          newOutput,
          window: {..._fakeWindowJson, 'name': 'Replacement helper'},
        );
        var opens = 0;

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => opens++ == 0 ? oldControl : newControl);

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        var streamClosed = false;
        final subscription = service
            .watchWindowChanges(session, 'work')
            .listen((_) {}, onDone: () => streamClosed = true);

        expect(
          (await service.listWindows(session, 'work')).single.name,
          'Old helper',
        );
        await service.resetServerRuntime(897, 'work');
        expect(streamClosed, isFalse);
        expect(
          (await service.refreshWindows(session, 'work')).single.name,
          'Replacement helper',
        );
        expect(opens, 2);

        await subscription.cancel();
        await oldOutput.close();
        await newOutput.close();
        await service.clearCache(897);
      });

      test(
        'window actions prefer stable IDs and fall back to indices',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client);
          final output = StreamController<Uint8List>();
          final control = _buildRespondingControlSession(
            output,
            window: _fakeWindowJson,
          );
          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => control);
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          )..watchWindowChanges(session, 'work');
          addTearDown(() async {
            await service.clearCache(session.connectionId);
            await output.close();
          });

          await service.selectWindow(session, 'work', 2, windowId: '@7');
          await service.killWindow(session, 'work', 2, windowId: '@7');
          await service.killWindow(session, 'work', 2);

          final requests = verify(() => control.write(captureAny())).captured
              .map(
                (data) =>
                    jsonDecode(utf8.decode(data as List<int>))
                        as Map<String, Object?>,
              )
              .toList();
          expect(requests.map((request) => request['type']), [
            'select_window',
            'close_window',
            'close_window',
          ]);
          expect(requests.map((request) => request['windowId']), [
            '@7',
            '@7',
            null,
          ]);
          expect(requests.map((request) => request['windowIndex']), [
            null,
            null,
            2,
          ]);
        },
      );

      test('confirmedWindowSnapshot advances version when window_list arrives before window_closed', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client);
        final output = StreamController<Uint8List>();
        final control = _buildSilentControlSession(output);
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);

        void send(Map<String, Object?> frame) {
          output.add(Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')));
        }

        when(() => control.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          if (request['type'] == 'list_windows') {
            send({
              'id': request['id'],
              'type': 'window_list',
              'status': 'ok',
              'serverId': 'srv-1',
              'orderRevision': 1,
              'stateRevision': 1,
              'windows': [
                {
                  'index': 0,
                  'id': '@1',
                  'name': 'shell',
                  'active': false,
                  'command': 'zsh',
                },
                {
                  'index': 1,
                  'id': '@2',
                  'name': 'Claude',
                  'active': true,
                  'command': 'monkeymux',
                  'nativeAcpBridgeId': '0123456789abcdef0123456789abcdef',
                  'nativeAcpProviderId': 'claude-agent',
                },
              ],
            });
          } else if (request['type'] == 'close_window') {
            send({
              'type': 'window_list',
              'status': 'ok',
              'serverId': 'srv-1',
              'orderRevision': 2,
              'stateRevision': 2,
              'windows': [
                {
                  'index': 0,
                  'id': '@1',
                  'name': 'shell',
                  'active': true,
                  'command': 'zsh',
                },
              ],
            });
            send({
              'id': request['id'],
              'type': 'window_closed',
              'status': 'ok',
            });
          }
        });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        final sub = service.watchWindowChanges(session, 'work').listen((_) {});
        addTearDown(() async {
          await sub.cancel();
          await service.clearCache(session.connectionId);
          await output.close();
        });

        expect(service.confirmedWindowSnapshot(session, 'work'), isNull);
        await service.listWindows(session, 'work');
        final beforeClose = service.confirmedWindowSnapshot(session, 'work');
        expect(beforeClose, isNotNull);
        expect(beforeClose!.windows.map((w) => w.id), ['@1', '@2']);

        await service.killWindow(session, 'work', 1, windowId: '@2');
        final afterClose = service.confirmedWindowSnapshot(session, 'work');
        expect(afterClose, isNotNull);
        expect(afterClose!.version, greaterThan(beforeClose.version));
        expect(afterClose.windows.map((w) => w.id), ['@1']);
        expect(afterClose.windows.single.isActive, isTrue);
      });

      for (final serverKnowsCommand in [true, false]) {
        test('replays the active window without naming it '
            '(server knows the command: $serverKnowsCommand)', () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client);
          final output = StreamController<Uint8List>();
          final control = _buildSilentControlSession(output);
          final requests = <Map<String, Object?>>[];
          when(() => control.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            requests.add(request);
            scheduleMicrotask(() {
              if (request['type'] == 'replay_active_window' &&
                  !serverKnowsCommand) {
                _respondToControlError(output, request);
              } else {
                _respondToWindowListRequest(
                  output,
                  request,
                  terminalBracketedPasteMode: false,
                );
              }
            });
          });
          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => control);
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          )..watchWindowChanges(session, 'work');
          addTearDown(() async {
            await service.clearCache(session.connectionId);
            await output.close();
          });

          final replayed = await service.replayActiveWindow(
            session,
            'work',
            clientImageSignatures: {7: 42},
          );

          expect(replayed, serverKnowsCommand);
          final request = requests.singleWhere(
            (request) => request['type'] == 'replay_active_window',
          );
          expect(request['clientId'], session.monkeyMuxClientId);
          expect(request['haveImageSignatures'], {'7': 42});
          expect(request, isNot(contains('windowId')));
          expect(request, isNot(contains('windowIndex')));
        });
      }

      test('new agent windows carry a command to restore them with', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client);
        final output = StreamController<Uint8List>();
        final control = _buildRespondingControlSession(
          output,
          window: _fakeWindowJson,
        );
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);
        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        )..watchWindowChanges(session, 'work');
        addTearDown(() async {
          await service.clearCache(session.connectionId);
          await output.close();
        });

        await service.createWindow(
          session,
          'work',
          command: "hermes --profile 'alfred'",
        );
        await service.createWindow(session, 'work', command: 'htop');
        await service.createWindow(session, 'work');

        final requests = verify(() => control.write(captureAny())).captured
            .map(
              (data) =>
                  jsonDecode(utf8.decode(data as List<int>))
                      as Map<String, Object?>,
            )
            .where((request) => request['type'] == 'create_window')
            .toList();
        expect(requests.map((request) => request['restoreCommand']), [
          "hermes --profile 'alfred' --continue",
          null,
          null,
        ]);
      });

      test(
        'preserves an exact bracketed paste in one control request',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 899);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            requests.add(request);
            final hello = jsonEncode({
              'type': 'hello',
              'status': 'ok',
              'version': '0.1.151',
              'capabilities': ['inject-input-bracketed-paste'],
            });
            final response = jsonEncode({
              'id': request['id'],
              'type': 'input_injected',
              'status': 'ok',
            });
            scheduleMicrotask(
              () => stdoutController.add(
                Uint8List.fromList(utf8.encode('$hello\n$response\n')),
              ),
            );
          });

          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          )..watchWindowChanges(session, 'work');
          const paste = '\x1b[200~/tmp/image.png \x1b[201~';

          expect(
            service.supportsBracketedPasteControlInput(session, 'work'),
            isFalse,
          );
          expect(
            await service.injectInput(
              session,
              'work',
              paste,
              windowId: '@7',
              bracketedPaste: true,
            ),
            isTrue,
          );
          expect(requests, hasLength(1));
          expect(requests.single['type'], 'inject_input');
          expect(requests.single['clientId'], session.monkeyMuxClientId);
          expect(requests.single['windowId'], '@7');
          expect(requests.single['data'], paste);
          expect(requests.single['bracketedPaste'], isTrue);
          expect(
            service.supportsBracketedPasteControlInput(session, 'work'),
            isTrue,
          );

          await stdoutController.close();
          await service.clearCache(899);
          expect(
            service.supportsBracketedPasteControlInput(session, 'work'),
            isFalse,
          );
        },
      );
    });

    group('MonkeyMux client visibility', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      Future<
        ({
          MonkeyMuxService service,
          SshSession session,
          _FakeVisibilityServer server,
        })
      >
      start({
        required List<String> capabilities,
        required int connectionId,
        Duration retryDelay = const Duration(hours: 1),
        Duration? responseTimeout,
        bool terminalViewHidden = false,
        ConnectionViewers? titleViewers,
      }) async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: connectionId)
          ..terminalViewHidden = terminalViewHidden;
        final server = _FakeVisibilityServer(capabilities: capabilities);
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => server.connect());
        final service = MonkeyMuxService(
          installer: installer,
          titleViewers: titleViewers,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          controlResponseTimeout: responseTimeout,
          clientVisibilityRetryDelay: retryDelay,
        );
        final events = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        addTearDown(() async {
          await events.cancel();
          await service.clearCache(connectionId);
          for (final output in server.outputs) {
            await output.close();
          }
        });
        expect(await service.listWindows(session, 'work'), isEmpty);
        await pumpEventQueue();
        return (service: service, session: session, server: server);
      }

      for (final supported in [false, true]) {
        test(
          'viewing a native chat preserves terminal focus (view-acp-window: $supported)',
          () async {
            final (:service, :session, :server) = await start(
              capabilities: [if (supported) 'view-acp-window'],
              connectionId: 944,
            );
            const bridge = '0123456789abcdef0123456789abcdef';
            await service.viewAcpWindow(session, 'work', bridge);
            await pumpEventQueue();
            expect(server.views, supported ? [bridge] : isEmpty);
            final chat = {
              'deviceId': 'device',
              'foreground': true,
              'bridgeId': bridge,
              'acpSessionRef': 'f' * 64,
            };
            await service.runPushControl(session, 'work', {
              'type': 'push_presence',
              'push': chat,
            });
            expect(
              server.presence.single,
              supported ? chat : {'deviceId': 'device', 'foreground': false},
            );
            const terminal = {'deviceId': 'device', 'foreground': true};
            await service.runPushControl(session, 'work', {
              'type': 'push_presence',
              'push': terminal,
            });
            expect(server.presence.last, terminal);
            session.setTerminalParsingPaused(paused: true);
            const background = {
              'deviceId': 'device',
              'foreground': false,
              'local': true,
              'alerts': true,
              'notices': true,
              'bridges': [bridge],
            };
            await service.runPushControl(session, 'work', {
              'type': 'push_presence',
              'push': background,
            });
            expect(server.presence.last, {
              ...background,
              'alerts': supported,
              'notices': supported,
            });
          },
        );
      }

      test('a failed alert acknowledgement does not block a chat', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['view-acp-window'],
          connectionId: 956,
        );
        server.failView = true;
        await service.viewAcpWindow(session, 'work', 'a' * 32);
        await pumpEventQueue();
        expect(server.views, ['a' * 32]);
      });

      test('a hidden chat reports that it cannot answer queries until parsing resumes', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['client-visibility', 'view-acp-window'],
          connectionId: 948,
        );
        session.setTerminalParsingPaused(paused: true);
        service.setClientHidden(session, 'work', hidden: true);
        await pumpEventQueue();
        expect(server.paused.last, isTrue);
        session.setTerminalParsingPaused(paused: false);
        service.setClientHidden(session, 'work', hidden: true);
        await pumpEventQueue();
        expect(server.paused.last, isFalse);
      });

      test('sends the state on connect, then each change once', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['client-visibility'],
          connectionId: 941,
        );
        expect(server.requests, [(0, false)]);

        service
          ..setClientHidden(session, 'work', hidden: true)
          ..setClientHidden(session, 'work', hidden: true);
        await pumpEventQueue();
        service
          ..setClientHidden(session, 'work', hidden: false)
          ..setClientHidden(session, 'work', hidden: false);
        await pumpEventQueue();
        expect(server.requests, [(0, false), (0, true), (0, false)]);
      });

      for (final supported in [false, true]) {
        test('asks for output in batches while out of sight (output-pace-v1: '
            '$supported)', () async {
          final level = UserEngagementMonitor.instance.level;
          addTearDown(() => level.value = UserEngagement.interacting);
          final (:service, :session, :server) = await start(
            capabilities: [
              'client-visibility',
              if (supported) 'output-pace-v1',
            ],
            connectionId: 957,
          );
          expect(server.paces, [null]);

          Future<void> become(UserEngagement next) async {
            level.value = next;
            service.syncWhatIsShown();
            await pumpEventQueue();
          }

          // On screen, watching is as live as touching.
          await become(UserEngagement.watching);
          expect(server.paces, [null]);

          await become(UserEngagement.away);
          await become(UserEngagement.interacting);
          expect(server.paces, [
            null,
            if (supported) ...[120000, null],
          ]);
          expect(server.away, [
            false,
            if (supported) ...[true, false],
          ]);

          // Behind another screen, and behind Home with its preview.
          service.setClientHidden(session, 'work', hidden: true);
          await pumpEventQueue();
          expect(server.paces.last, supported ? 1000 : isNull);
          session.previewed.value = true;
          await pumpEventQueue();
          expect(server.paces.last, supported ? 150 : isNull);
          expect(server.away.last, isFalse);
          session.previewed.value = false;
          await pumpEventQueue();
          expect(server.paces.last, supported ? 1000 : isNull);
        });
      }

      for (final supported in [false, true]) {
        test('asks for the titles of other windows while a list shows them '
            '(output-pace-v1: $supported)', () async {
          final viewers = ConnectionViewers();
          addTearDown(viewers.dispose);
          final (:service, :session, :server) = await start(
            capabilities: [
              'client-visibility',
              if (supported) 'output-pace-v1',
            ],
            connectionId: 958,
            titleViewers: viewers,
          );
          viewers.addListener(service.syncWhatIsShown);
          expect(server.titlesHidden, [supported]);

          viewers.add(1);
          await pumpEventQueue();
          expect(server.titlesHidden, [supported]);

          final release = viewers.add(958);
          await pumpEventQueue();
          expect(server.titlesHidden, [supported, if (supported) false]);

          release();
          await pumpEventQueue();
          expect(server.titlesHidden, [
            supported,
            if (supported) ...[false, true],
          ]);
          // Hiding titles is not a reason to batch the terminal's output.
          expect(server.paces.whereType<Object>(), isEmpty);
          expect(server.away, everyElement(isFalse));

          // Behind another page, not even the active window's title shows.
          service.setClientHidden(session, 'work', hidden: true);
          await pumpEventQueue();
          expect(server.away.last, supported);
          final list = viewers.add(958);
          await pumpEventQueue();
          expect(server.away.last, isFalse);
          list();
          await pumpEventQueue();
          expect(server.away.last, supported);
          session.previewed.value = true;
          await pumpEventQueue();
          expect(server.away.last, isFalse);
        });
      }

      group('the title of the active window', () {
        int epoch({int behind = 0}) =>
            DateTime.now().millisecondsSinceEpoch ~/ 1000 - behind;
        Map<String, Object?> codex({
          String title = '\u280b store',
          String? sessionTitle = 'Refactor the store',
          bool active = true,
          int behind = 0,
        }) => {
          'id': '@1',
          'index': 0,
          'name': 'codex',
          'active': active,
          'currentCommand': 'codex',
          'paneTitle': title,
          'agentTool': 'codex',
          'agentSessionTitle': ?sessionTitle,
          'lastActivityEpochSeconds': epoch(behind: behind),
        };
        Map<String, Object?> claude({
          bool active = false,
          String? sessionTitle,
        }) => {
          'id': '@2',
          'index': 1,
          'name': 'claude',
          'active': active,
          'currentCommand': 'claude',
          'paneTitle': 'Move the lock',
          'agentTool': 'claude',
          'agentSessionTitle': ?sessionTitle,
          'lastActivityEpochSeconds': epoch(),
        };

        for (final supported in [false, true]) {
          test('is reported as hidden while nothing shows it '
              '(output-pace-v1: $supported)', () async {
            final level = UserEngagementMonitor.instance.level;
            addTearDown(() => level.value = UserEngagement.interacting);
            final viewers = ConnectionViewers();
            addTearDown(viewers.dispose);
            final (:service, :session, :server) = await start(
              capabilities: [
                'client-visibility',
                if (supported) 'output-pace-v1',
              ],
              connectionId: 961,
              titleViewers: viewers,
            );
            viewers.addListener(service.syncWhatIsShown);
            expect(server.titleHidden, [null]);

            // Each step says what the server is told, once, or nothing.
            var told = 1;
            Future<void> expectTold(List<String?> next) async {
              await pumpEventQueue();
              expect(server.titleHidden.skip(told), supported ? next : isEmpty);
              told = server.titleHidden.length;
            }

            server.sendWindows([codex(), claude()]);
            await expectTold(['@1']);
            for (var frame = 0; frame < 5; frame++) {
              server.sendWindow(codex(title: '\u2819 store $frame'));
            }
            await expectTold([]);

            // The bar shows the program's title until it knows the session's.
            server.sendWindow(codex(sessionTitle: null));
            await expectTold([null]);
            server.sendWindow(codex());
            await expectTold(['@1']);
            server.sendWindows([codex(active: false), claude(active: true)]);
            await expectTold([null]);
            server.sendWindow(claude(active: true, sessionTitle: 'Move it'));
            await expectTold(['@2']);
            server.sendWindows([codex(), claude()]);
            await expectTold(['@1']);

            // Its icon follows the program's title if nothing else names the
            // agent.
            server.sendWindow(
              codex(title: 'Codex')
                ..['currentCommand'] = 'node'
                ..remove('agentTool'),
            );
            await expectTold([null]);
            server.sendWindow(codex());
            await expectTold(['@1']);

            session.previewed.value = true;
            await expectTold([null]);
            session.previewed.value = false;
            await expectTold(['@1']);

            // Nothing is worth a packet while the app is away.
            level.value = UserEngagement.away;
            service.syncWhatIsShown();
            await pumpEventQueue();
            told = server.titleHidden.length;
            server
              ..sendWindow(codex(sessionTitle: null))
              ..sendWindow(codex());
            await expectTold([]);
            level.value = UserEngagement.watching;
            service.syncWhatIsShown();
            await expectTold(['@1']);

            if (!supported) return;
            final release = viewers.add(961);
            await expectTold([null]);
            release();
            await expectTold(['@1']);
          });
        }

        test('is hidden after a reconnection only once the host reports '
            'recent activity again', () async {
          final viewers = ConnectionViewers();
          addTearDown(viewers.dispose);
          final (:service, session: _, :server) = await start(
            capabilities: ['client-visibility', 'output-pace-v1'],
            connectionId: 963,
            titleViewers: viewers,
          );
          viewers.addListener(service.syncWhatIsShown);
          server.sendWindows([codex()]);
          await pumpEventQueue();
          expect(server.titleHidden, [null, '@1']);

          // The host's clock went back meanwhile. The windows from before still
          // look recent.
          server.dropConnection();
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (server.requests.length < 3 &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          await pumpEventQueue();
          expect(server.requests.last, (1, false));
          expect(server.titleHidden, [null, '@1', null]);
          server
            ..sendWindows([codex(behind: 12)])
            ..sendWindow(codex(title: 'store', behind: 12));
          await pumpEventQueue();
          expect(server.titleHidden, hasLength(3));

          server.sendWindow(codex());
          await pumpEventQueue();
          expect(server.titleHidden, [null, '@1', null, '@1']);
        });

        /// Fails if an agent that keeps working could count as idle after an
        /// update that read as [secondsOld]. While its title is hidden, the next
        /// one can take five seconds, and one more on the way.
        void expectNeverIdle(_FakeVisibilityServer server, int secondsOld) {
          final wait = server.titleHidden.last == null ? 0 : 6;
          expect(
            isTerminalWindowIdleForRestart(
              TmuxWindow(
                index: 0,
                id: '@1',
                name: 'codex',
                isActive: true,
                currentCommand: 'codex',
                agentSessionTitle: 'Refactor the store',
                lastActivityEpochSeconds: epoch(behind: secondsOld + wait),
              ),
            ),
            isFalse,
            reason: 'activity read as $secondsOld s old',
          );
        }

        test('is shown again once the host clock goes back', () async {
          final viewers = ConnectionViewers();
          addTearDown(viewers.dispose);
          final (:service, session: _, :server) = await start(
            capabilities: ['client-visibility', 'output-pace-v1'],
            connectionId: 964,
            titleViewers: viewers,
          );
          viewers.addListener(service.syncWhatIsShown);
          for (var back = 1; back <= 14; back++) {
            server.sendWindows([codex(), claude()]);
            await pumpEventQueue();
            expect(server.titleHidden.last, '@1');
            // Another agent's window says nothing about this one.
            server
              ..sendWindow(codex(title: 'store', behind: back))
              ..sendWindow(claude());
            await pumpEventQueue();
            expectNeverIdle(server, back);
          }
          expect(server.titleHidden.last, isNull);
          final told = server.titleHidden.length;
          server.sendWindow(codex(behind: 14));
          await pumpEventQueue();
          expect(server.titleHidden, hasLength(told));
        });

        test('is shown again if a reconnection first lists activity from '
            'before the host clock went back', () async {
          final viewers = ConnectionViewers();
          addTearDown(viewers.dispose);
          final (:service, session: _, :server) = await start(
            capabilities: ['client-visibility', 'output-pace-v1'],
            connectionId: 965,
            titleViewers: viewers,
          );
          viewers.addListener(service.syncWhatIsShown);
          server
            ..sendWindows([codex()])
            ..dropConnection();
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (server.connections.length < 2 &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          await pumpEventQueue();
          expect(server.requests.last, (1, false));
          server.sendWindows([codex(behind: 2)]);
          await pumpEventQueue();
          server.sendWindow(codex(title: 'store', behind: 14));
          await pumpEventQueue();
          expect(server.titleHidden.last, isNull);
          expectNeverIdle(server, 14);
        });

        test('costs one message when an idle window changes', () async {
          final viewers = ConnectionViewers();
          addTearDown(viewers.dispose);
          final (:service, session: _, :server) = await start(
            capabilities: ['client-visibility', 'output-pace-v1'],
            connectionId: 966,
            titleViewers: viewers,
          );
          viewers.addListener(service.syncWhatIsShown);
          server.sendWindows([codex(), claude()]);
          await pumpEventQueue();
          expect(server.titleHidden, [null, '@1']);
          for (var i = 0; i < 5; i++) {
            final idle = codex(sessionTitle: 'Name $i', behind: 600);
            server.sendWindow(idle);
            await pumpEventQueue();
            // The other agent works.
            server.sendWindows([idle, claude()]);
            await pumpEventQueue();
          }
          expect(server.titleHidden, [null, '@1', null]);
          server
            ..sendWindow(codex())
            ..sendWindow(codex(title: 'store'));
          await pumpEventQueue();
          expect(server.titleHidden, [null, '@1', null, '@1']);
        });

        // The server sends a hidden title, and the window's activity with it,
        // only every five seconds. A host whose clock is behind makes that
        // activity look older still.
        for (final behind in [0, 4, 10, 14]) {
          test('never makes a working agent idle for a restart, with a host '
              'clock $behind s behind', () async {
            final viewers = ConnectionViewers();
            addTearDown(viewers.dispose);
            final (:service, session: _, :server) = await start(
              capabilities: ['client-visibility', 'output-pace-v1'],
              connectionId: 962,
              titleViewers: viewers,
            );
            viewers.addListener(service.syncWhatIsShown);
            server.sendWindows([codex(behind: behind)]);
            await pumpEventQueue();
            final hidden = server.titleHidden.last == '@1';
            expect(hidden, behind < 5);

            TmuxWindow agent({required int secondsOld}) => TmuxWindow(
              index: 0,
              id: '@1',
              name: 'codex',
              isActive: true,
              currentCommand: 'codex',
              agentSessionTitle: 'Refactor the store',
              lastActivityEpochSeconds: epoch(behind: secondsOld),
            );
            const interval = 5;
            expect(
              isTerminalWindowIdleForRestart(
                agent(secondsOld: behind + (hidden ? interval + 1 : 0)),
              ),
              isFalse,
            );
          });
        }
      });

      test(
        'resends a failed change, and the state on every reconnection',
        () async {
          var now = DateTime.utc(2026);
          final (:service, :session, :server) = await withClock(
            Clock(() => now),
            () => start(capabilities: ['client-visibility'], connectionId: 943),
          );
          service.setClientHidden(session, 'work', hidden: true);
          await pumpEventQueue();

          // Coming back to the foreground fails after the server took the hide.
          server.failVisibility = true;
          service.setClientHidden(session, 'work', hidden: false);
          await pumpEventQueue();
          // The same state again is not taken as already sent.
          service.setClientHidden(session, 'work', hidden: false);
          await pumpEventQueue();
          expect(server.requests, [
            (0, false),
            (0, true),
            (0, false),
            (0, false),
          ]);

          // A new control connection gets the state, though the observer is the
          // same one.
          server
            ..failVisibility = false
            ..dropConnection();
          Future<void> requestAfter(int count) async {
            final deadline = DateTime.now().add(const Duration(seconds: 5));
            while (server.requests.length <= count &&
                DateTime.now().isBefore(deadline)) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            await pumpEventQueue();
          }

          await requestAfter(4);
          expect(server.connections, hasLength(2));
          expect(server.requests.last, (1, false));
          final sent = server.requests.length;

          // A connection that stayed up resets the reconnection backoff.
          now = now.add(const Duration(seconds: 10));
          server.dropConnection();
          await requestAfter(sent);
          await pumpEventQueue();
          expect(server.connections, hasLength(3));
          expect(server.requests.skip(sent), [(2, false)]);
        },
      );

      test(
        'a hide answered late cannot hold back the foreground update',
        () async {
          final (:service, :session, :server) = await start(
            capabilities: ['client-visibility'],
            connectionId: 945,
            retryDelay: const Duration(milliseconds: 10),
            responseTimeout: const Duration(milliseconds: 200),
          );
          expect(server.requests, [(0, false)]);

          // The server applies the hide, but its answer is late.
          server.holdVisibility = true;
          service.setClientHidden(session, 'work', hidden: true);
          await pumpEventQueue();
          expect(server.hidden, isTrue);

          // Back in the foreground before the hide times out: the visible state
          // the server acknowledged earlier no longer describes it.
          service.setClientHidden(session, 'work', hidden: false);
          await pumpEventQueue();
          expect(server.requests, [(0, false), (0, true), (0, false)]);
          expect(server.hidden, isFalse);

          // Both time out on a channel that stays busy, so it is not recycled;
          // the unanswered foreground update is sent again.
          server.sendEvent();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          server
            ..sendEvent()
            ..holdVisibility = false;
          await Future<void>.delayed(const Duration(milliseconds: 250));
          await pumpEventQueue();
          expect(server.connections, hasLength(1));
          expect(server.requests, [
            (0, false),
            (0, true),
            (0, false),
            (0, false),
          ]);
          expect(server.hidden, isFalse);

          // The late answers change nothing.
          server.releaseHeld();
          await pumpEventQueue();
          service.setClientHidden(session, 'work', hidden: false);
          await pumpEventQueue();
          expect(server.requests, hasLength(4));
          expect(server.hidden, isFalse);
        },
      );

      test('retries a failed send on a live connection', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['client-visibility'],
          connectionId: 944,
          retryDelay: const Duration(milliseconds: 10),
        );
        // Only the first send fails, so the retry is answered whenever its
        // timer fires; turning failures off after a pause raced that timer on a
        // loaded machine and failed the retry too.
        server.failNextVisibility = 1;
        service.setClientHidden(session, 'work', hidden: true);
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (server.requests.length < 3 &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(server.requests, [(0, false), (0, true), (0, true)]);
        expect(server.hidden, isTrue);

        // Acknowledged, it is not sent again.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(server.requests, hasLength(3));
      });

      test('a session hidden before it attached connects hidden', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['client-visibility'],
          connectionId: 946,
          terminalViewHidden: true,
        );
        expect(server.requests, [(0, true)]);
        expect(server.hidden, isTrue);
      });

      test('a cleared cache keeps the session hidden on reconnect', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['client-visibility'],
          connectionId: 947,
        );
        service.setClientHidden(session, 'work', hidden: true);
        await pumpEventQueue();
        expect(server.requests, [(0, false), (0, true)]);

        // A reconnection while in the background starts over with new state.
        await service.clearCache(947);
        final events = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        addTearDown(events.cancel);
        expect(await service.listWindows(session, 'work'), isEmpty);
        await pumpEventQueue();
        expect(server.requests.last, (1, true));
        expect(server.hidden, isTrue);
      });

      test('sends nothing to a server without the capability', () async {
        final (:service, :session, :server) = await start(
          capabilities: ['inject-input-bracketed-paste'],
          connectionId: 942,
        );
        service.setClientHidden(session, 'work', hidden: true);
        await pumpEventQueue();
        expect(server.requests, isEmpty);
      });
      test(
        'includes cellWidth and cellHeight in resize and focusClient requests',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 901);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            requests.add(request);
            final responseType = request['type'] == 'focus_client'
                ? 'client_focused'
                : 'resized';
            final response = jsonEncode({
              'id': request['id'],
              'type': responseType,
              'status': 'ok',
              if (responseType == 'client_focused') 'focusChanged': true,
            });
            scheduleMicrotask(
              () => stdoutController.add(
                Uint8List.fromList(utf8.encode('$response\n')),
              ),
            );
          });

          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          )..watchWindowChanges(session, 'work');

          await service.resizeTerminal(
            session,
            'work',
            columns: 48,
            rows: 36,
            cellWidth: 8,
            cellHeight: 19,
          );
          final focused = await service.focusClient(
            session,
            'work',
            columns: 48,
            rows: 36,
            cellWidth: 10,
            cellHeight: 20,
          );

          expect(focused, isTrue);
          expect(requests, hasLength(2));
          expect(requests[0]['type'], 'resize');
          expect(requests[0]['cellWidth'], 8);
          expect(requests[0]['cellHeight'], 19);
          expect(requests[1]['type'], 'focus_client');
          expect(requests[1]['cellWidth'], 10);
          expect(requests[1]['cellHeight'], 20);

          await stdoutController.close();
          await service.clearCache(901);
        },
      );
    });

    group('MonkeyMux control channel timeout', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      test('listWindows fails instead of hanging when no response arrives', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 900);
        // A control channel that opens successfully but never emits a response
        // line reproduces the stuck window switcher: without a timeout the
        // request completer would never resolve.
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controlSession);

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          controlResponseTimeout: const Duration(milliseconds: 80),
        );

        // Registering the observer routes listWindows through the persistent
        // control channel, which is the path that previously lacked a timeout.
        final stuckReload = (service..watchWindowChanges(session, 'work'))
            .listWindows(session, 'work');

        await expectLater(stuckReload, throwsA(isA<TimeoutException>()));

        // A subsequent reload succeeds once the control channel responds, proving
        // the timeout unblocks the window switcher instead of wedging it.
        final reconnectController = StreamController<Uint8List>();
        final reconnectSession = _buildRespondingControlSession(
          reconnectController,
          window: _fakeWindowJson,
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => reconnectSession);

        final windows = await service.listWindows(session, 'work');
        expect(windows, hasLength(1));
        expect(windows.single.name, 'Codex');

        await reconnectController.close();
        await stdoutController.close();
        await service.clearCache(900);
      });

      test(
        'refreshWindows starts a new query after an older request fails',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 901);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            requests.add(jsonDecode(utf8.decode(data)) as Map<String, Object?>);
          });

          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          )..watchWindowChanges(session, 'work');
          final firstRequest = service.listWindows(session, 'work');
          final freshRequest = service.refreshWindows(session, 'work');
          await pumpEventQueue();

          expect(requests, hasLength(1));
          _respondToControlError(stdoutController, requests.single);
          await expectLater(
            firstRequest,
            throwsA(isA<MonkeyMuxInstallException>()),
          );
          await pumpEventQueue();

          expect(requests, hasLength(2));
          _respondToWindowListRequest(
            stdoutController,
            requests.last,
            terminalBracketedPasteMode: true,
          );
          final windows = await freshRequest;

          expect(windows.single.terminalBracketedPasteMode, isTrue);

          await stdoutController.close();
          await service.clearCache(901);
        },
      );
      test('listWindows fails instead of hanging when the watcher is disposed', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 902);
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controlSession);

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        final subscription = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        final stuckReload = service.listWindows(session, 'work');
        final reloadFailed = expectLater(
          stuckReload,
          throwsA(isA<MonkeyMuxInstallException>()),
        );
        await pumpEventQueue();

        // Tearing down the last window-change listener disposes the shared
        // control channel. The in-flight reload used to stay pending forever,
        // and because it is cached as the shared window-list request every
        // later reload reused it, leaving the switcher on a perpetual spinner.
        await subscription.cancel();
        await reloadFailed;

        final reconnectController = StreamController<Uint8List>();
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _buildRespondingControlSession(
            reconnectController,
            window: _fakeWindowJson,
          ),
        );
        final resubscribed = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});

        final windows = await service.listWindows(session, 'work');
        expect(windows, hasLength(1));
        expect(windows.single.name, 'Codex');

        await resubscribed.cancel();
        await reconnectController.close();
        await stdoutController.close();
        await service.clearCache(902);
      });

      test('listWindows recovers after the control channel never opens', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 903);
        final neverOpens = Completer<SSHSession>();

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        // A channel open that never resolves used to block runCommand before the
        // request deadline was armed, so no timeout could ever fire.
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => neverOpens.future);

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          controlResponseTimeout: const Duration(milliseconds: 80),
        )..watchWindowChanges(session, 'work');

        await expectLater(
          service.listWindows(session, 'work'),
          throwsA(isA<TimeoutException>()),
        );

        // The wedged start attempt must not be reused: every later reload would
        // await the same dead future and time out without opening a channel.
        final reconnectController = StreamController<Uint8List>();
        final reconnectSession = _buildRespondingControlSession(
          reconnectController,
          window: _fakeWindowJson,
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => reconnectSession);

        final windows = await service.listWindows(session, 'work');
        expect(windows, hasLength(1));
        expect(windows.single.name, 'Codex');

        // A channel that opens after its attempt timed out is destroyed rather
        // than installed over the live one.
        final abandoned = _buildSilentControlSession(
          StreamController<Uint8List>(),
        );
        final underlying = MockUnderlyingSshChannel();
        when(() => abandoned.channel).thenReturn(underlying);
        neverOpens.complete(abandoned);
        await pumpEventQueue();
        verify(underlying.destroy).called(1);

        await reconnectController.close();
        await service.clearCache(903);
      });

      test(
        'low-priority run_command timeout keeps a live control channel',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 905);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            requests.add(jsonDecode(utf8.decode(data)) as Map<String, Object?>);
          });

          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            // Only the probe may time out: the requests the test answers get a
            // deadline load cannot reach.
            controlResponseTimeout: const Duration(seconds: 30),
            lowPriorityControlResponseTimeout: const Duration(milliseconds: 80),
          )..watchWindowChanges(session, 'work');
          // The server runs run_command asynchronously, so a slow probe never
          // blocks other traffic. Its timeout used to recycle the whole channel
          // and fail every pending window switch along with it.
          final probe = service.runClientCommand(
            session,
            'work',
            'slow-probe',
            priority: SshExecPriority.low,
          );
          final windows = service.listWindows(session, 'work');
          // Flush microtasks only: a timer turn here would let the probe's
          // deadline fire before the window list answer marks the channel
          // live, however slowly the test runs.
          for (var turn = 0; turn < 100 && requests.length < 2; turn++) {
            await Future<void>.value();
          }
          expect(requests, hasLength(2));
          _respondToWindowListRequest(
            stdoutController,
            requests.singleWhere((request) => request['type'] != 'run_command'),
            terminalBracketedPasteMode: false,
          );
          expect(await windows, hasLength(1));

          await expectLater(probe, throwsA(isA<TimeoutException>()));
          verifyNever(controlSession.close);

          final reload = service.refreshWindows(session, 'work');
          await pumpEventQueue();
          expect(requests, hasLength(3));
          _respondToWindowListRequest(
            stdoutController,
            requests.last,
            terminalBracketedPasteMode: true,
          );
          expect((await reload).single.terminalBracketedPasteMode, isTrue);
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);

          await stdoutController.close();
          await service.clearCache(905);
        },
      );

      test('low-priority timeout on a silent channel recycles it', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 906);
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controlSession);

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
          controlResponseTimeout: const Duration(milliseconds: 80),
        )..watchWindowChanges(session, 'work');

        await expectLater(
          service.runClientCommand(
            session,
            'work',
            'slow-probe',
            priority: SshExecPriority.low,
          ),
          throwsA(isA<TimeoutException>()),
        );
        await pumpEventQueue();
        verify(controlSession.close).called(1);

        await stdoutController.close();
        await service.clearCache(906);
      });

      testWidgets(
        'queued command waits for channel open timeout instead of aborting at '
        'response timeout',
        (tester) async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 907);
          final opening = Completer<SSHSession>();
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) => opening.future);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            requests.add(jsonDecode(utf8.decode(data)) as Map<String, Object?>);
          });

          // Response timeout is 100ms, so _channelOpenTimeout is 200ms.
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            controlResponseTimeout: const Duration(milliseconds: 100),
          )..watchWindowChanges(session, 'work');

          final windowsFuture = service.listWindows(session, 'work');
          // Advance past the 100ms response timeout while SSH exec is still
          // opening (150ms < 200ms open timeout). The request must survive.
          await tester.pump(const Duration(milliseconds: 150));
          expect(requests, isEmpty);

          opening.complete(controlSession);
          await tester.pump();
          expect(requests, hasLength(1));

          // Once written, the response timeout (100ms) applies from send time,
          // so answering at 50ms succeeds.
          await tester.pump(const Duration(milliseconds: 50));
          _respondToWindowListRequest(
            stdoutController,
            requests.single,
            terminalBracketedPasteMode: false,
          );
          final windows = await windowsFuture;
          expect(windows, hasLength(1));
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);

          await tester.runAsync(() async {
            await stdoutController.close();
            await service.clearCache(907);
          });
        },
      );

      testWidgets(
        'delayed helper preparation does not cut into the SSH open deadline',
        (tester) async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 909);
          final installGate = Completer<MonkeyMuxInstallation>();
          final opening = Completer<SSHSession>();
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) => installGate.future);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) => opening.future);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            requests.add(jsonDecode(utf8.decode(data)) as Map<String, Object?>);
          });

          // Response timeout is 100ms, so _channelOpenTimeout is 200ms and the
          // outer backstop is 300ms.
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            controlResponseTimeout: const Duration(milliseconds: 100),
          )..watchWindowChanges(session, 'work');

          final windowsFuture = service.listWindows(session, 'work');
          // Helper preparation takes 70ms, then SSH open takes 170ms (< 200ms
          // open timeout, total 240ms > 200ms).
          await tester.pump(const Duration(milliseconds: 70));
          installGate.complete(_fakeInstallation);
          await tester.pump(const Duration(milliseconds: 170));
          expect(requests, isEmpty);

          opening.complete(controlSession);
          await tester.pump();
          expect(requests, hasLength(1));
          // A request made while the channel is opening needs a fresh list
          // for initial session detection.
          expect(requests.single, isNot(contains('cached')));

          _respondToWindowListRequest(
            stdoutController,
            requests.single,
            terminalBracketedPasteMode: false,
          );
          expect(await windowsFuture, hasLength(1));

          // Once connected, a paste can use the cached list. Process updates
          // will follow on the established channel.
          final next = service.refreshWindows(session, 'work');
          await tester.pump();
          expect(requests, hasLength(2));
          expect(requests.last['cached'], isTrue);
          _respondToWindowListRequest(
            stdoutController,
            requests.last,
            terminalBracketedPasteMode: false,
          );
          expect(await next, hasLength(1));

          await tester.runAsync(() async {
            await stdoutController.close();
            await service.clearCache(909);
          });
        },
      );

      testWidgets('window edits wait until the helper replies to a launch', (
        tester,
      ) async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 910);
        final output = StreamController<Uint8List>();
        final control = _buildSilentControlSession(output);
        final requests = <String, Object?>{};
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);
        when(() => control.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          requests[request['type']! as String] = request['id'];
        });
        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        )..watchWindowChanges(session, 'work');

        void respond(String command, String type) {
          expect(requests, contains(command));
          final line = jsonEncode({'id': requests[command], 'type': type});
          output.add(utf8.encode('$line\n'));
        }

        final launch = service.createWindow(session, 'work');
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final selection = service.selectWindow(session, 'work', 0);
        await tester.pump();
        await tester.pump(const Duration(seconds: 8));
        final check = service.listWindows(session, 'work');
        await tester.pump();
        respond('list_windows', 'window_list');
        await tester.pump();
        await check;
        await tester.pump(const Duration(seconds: 3));
        respond('create_window', 'window_created');
        await tester.pump();
        await launch;
        respond('select_window', 'window_selected');
        await tester.pump();
        await selection;
        verifyNever(control.close);

        // A caller giving up on a second launch doesn't cancel the helper's
        // work. The next edit may still queue behind it on the live channel.
        final timeout = expectLater(
          service.createWindow(session, 'work'),
          throwsA(isA<TimeoutException>()),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 20));
        final refresh = service.listWindows(session, 'work');
        await tester.pump();
        respond('list_windows', 'window_list');
        await tester.pump();
        await refresh;
        await tester.pump(const Duration(seconds: 5));
        await timeout;
        final lateEdit = service.selectWindow(session, 'work', 0);
        await tester.pump();
        await tester.pump(const Duration(seconds: 11));
        respond('create_window', 'window_created');
        await tester.pump();
        // The helper can still have the selection queued after acknowledging
        // creation. Requests behind that edit also need the launch deadline.
        final replay = service.replayActiveWindow(session, 'work');
        await tester.pump();
        await tester.pump(const Duration(seconds: 11));
        respond('select_window', 'window_selected');
        respond('replay_active_window', 'window_replayed');
        await tester.pump();
        await lateEdit;
        expect(await replay, isTrue);
        verifyNever(control.close);

        // Once every reply arrives, new edits use ten seconds again.
        final ordinaryEdit = expectLater(
          service.selectWindow(session, 'work', 0),
          throwsA(isA<TimeoutException>()),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 10));
        await ordinaryEdit;

        await tester.runAsync(() async {
          await output.close();
          await service.clearCache(910);
        });
      });

      test(
        'normal-priority commands, launches and queued edits preserve active '
        'ACP streams on timeout',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 908)
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final requests = <Map<String, Object?>>[];

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            requests.add(request);
            if (request['type'] == 'ping' ||
                request['type'] == 'acp_stream_open') {
              stdoutController.add(
                Uint8List.fromList(
                  utf8.encode(
                    '${jsonEncode({
                      'type': 'hello',
                      'version': '0.1.271',
                      'capabilities': ['acp-stream-v1'],
                    })}\n'
                    '${jsonEncode({'type': 'ok', 'id': request['id']})}\n',
                  ),
                ),
              );
            }
          });

          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
            controlResponseTimeout: const Duration(milliseconds: 80),
          );
          final readyEvents =
              <({int hostId, int connectionId, String sessionName})>[];
          final readySub = MonkeyMuxService.controlChannelReady.listen(
            readyEvents.add,
          );
          addTearDown(readySub.cancel);

          final acpStream = await service.openAcpStream(session, 'a' * 32);
          expect(acpStream, isNotNull);
          var acpClosed = false;
          final acpSub = acpStream!.output.listen(
            (_) {},
            onDone: () => acpClosed = true,
          );
          addTearDown(acpSub.cancel);
          expect(
            readyEvents.any(
              (event) =>
                  event.connectionId == 908 && event.sessionName == 'work',
            ),
            isTrue,
          );

          // An edit can time out after its launch has already timed out.
          // Window lists and the native chat still share a live channel.
          final commandTimeout = expectLater(
            service.runClientCommand(session, 'work', 'pbpaste'),
            throwsA(isA<TimeoutException>()),
          );
          final createTimeout = expectLater(
            service.createWindow(session, 'work'),
            throwsA(isA<TimeoutException>()),
          );
          final editTimeout = expectLater(
            service.selectWindow(session, 'work', 0),
            throwsA(isA<TimeoutException>()),
          );
          final listFuture = service.listWindows(session, 'work');
          for (var turn = 0; turn < 100 && requests.length < 6; turn++) {
            await Future<void>.value();
          }
          _respondToWindowListRequest(
            stdoutController,
            requests.lastWhere((request) => request['type'] == 'list_windows'),
            terminalBracketedPasteMode: false,
          );
          expect(await listFuture, hasLength(1));

          await commandTimeout;
          await createTimeout;
          await editTimeout;
          // Let a recycled channel deliver onDone to the chat listener.
          await Future<void>.delayed(Duration.zero);
          expect(
            requests.where((r) => r['type'] == 'create_window'),
            hasLength(1),
          );
          expect(acpClosed, isFalse);
          verifyNever(controlSession.close);

          acpStream.close();
          await stdoutController.close();
          await service.clearCache(908);
        },
      );

      test('runClientCommand forwards stdin, timeoutMs, and keepPartialOutput and reports timedOut', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 912)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'work';
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);
        final writes = <Map<String, Object?>>[];
        when(() => controlSession.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          writes.add(request);
          final response = switch (request['type']) {
            'ping' => {'id': request['id'], 'type': 'pong', 'status': 'ok'},
            'run_command' => {
              'id': request['id'],
              'type': 'command_output',
              'status': 'ok',
              'data': 'partial-line\n',
              'timedOut': true,
            },
            _ => {
              'id': request['id'],
              'type': 'window_list',
              'status': 'ok',
              'windows': const <Object?>[],
            },
          };
          scheduleMicrotask(
            () => stdoutController.add(
              Uint8List.fromList(utf8.encode('${jsonEncode(response)}\n')),
            ),
          );
        });
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              scheduleMicrotask(
                () => stdoutController.add(
                  Uint8List.fromList(
                    utf8.encode(
                      '${jsonEncode({
                        'type': 'hello',
                        'status': 'ok',
                        'version': '0.1.283',
                        'capabilities': [monkeyMuxRunCommandOptionsCapability],
                      })}\n',
                    ),
                  ),
                ),
              );
              return controlSession;
            });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        expect(
          await service.supportsRunCommandOptions(session, 'work'),
          isTrue,
        );
        expect(
          await service.supportsWindowsRawRunCommand(session, 'work'),
          isFalse,
        );

        final result = await service.runClientCommand(
          session,
          'work',
          'node -e probe',
          stdin: 'payload\n',
          timeout: const Duration(seconds: 38),
          keepPartialOutputOnTimeout: true,
        );

        expect(result.output, 'partial-line\n');
        expect(result.timedOut, isTrue);
        expect(result.exitCode, isNull);
        expect(result.succeeded, isFalse);
        final runWrite = writes.singleWhere(
          (entry) => entry['type'] == 'run_command',
        );
        expect(runWrite['stdin'], 'payload\n');
        expect(runWrite['timeoutMs'], 38000);
        expect(runWrite['keepPartialOutput'], isTrue);

        await stdoutController.close();
        await service.clearCache(912);
      });

      test('runStreamingClientCommand delivers command_chunk frames before completion', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 914)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'work';
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);
        final writes = <Map<String, Object?>>[];
        final chunkReceived = Completer<void>();
        final allowFinish = Completer<void>();
        when(() => controlSession.write(any())).thenAnswer((invocation) {
          final bytes = invocation.positionalArguments.single as Uint8List;
          final request =
              jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
          writes.add(request);
          if (request['type'] == 'run_command') {
            scheduleMicrotask(() async {
              stdoutController.add(
                Uint8List.fromList(
                  utf8.encode(
                    '${jsonEncode({'id': request['id'], 'type': 'command_chunk', 'status': 'ok', 'stream': 'stdout', 'data': 'first-chunk\n'})}\n',
                  ),
                ),
              );
              await allowFinish.future;
              stdoutController.add(
                Uint8List.fromList(
                  utf8.encode(
                    '${jsonEncode({'id': request['id'], 'type': 'command_chunk', 'status': 'ok', 'stream': 'stdout', 'data': 'second-chunk\n'})}\n'
                    '${jsonEncode({'id': request['id'], 'type': 'command_output', 'status': 'ok', 'exitCode': 0})}\n',
                  ),
                ),
              );
            });
          } else {
            scheduleMicrotask(
              () => stdoutController.add(
                Uint8List.fromList(
                  utf8.encode(
                    '${jsonEncode({'id': request['id'], 'type': 'window_list', 'status': 'ok', 'windows': const <Object?>[]})}\n',
                  ),
                ),
              ),
            );
          }
        });
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          _,
        ) async {
          scheduleMicrotask(
            () => stdoutController.add(
              Uint8List.fromList(
                utf8.encode(
                  '${jsonEncode({
                    'type': 'hello',
                    'status': 'ok',
                    'version': '0.1.292',
                    'capabilities': [monkeyMuxRunCommandOptionsCapability, monkeyMuxRunCommandStreamCapability],
                  })}\n',
                ),
              ),
            ),
          );
          return controlSession;
        });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        expect(await service.supportsRunCommandStream(session, 'work'), isTrue);

        final streamedChunks = <String>[];
        final pending = service.runStreamingClientCommand(
          session,
          'work',
          'probe-cmd',
          stdoutOnly: true,
          onStdoutChunk: (chunk) {
            streamedChunks.add(chunk);
            if (!chunkReceived.isCompleted) chunkReceived.complete();
          },
        );
        await chunkReceived.future;
        expect(streamedChunks, ['first-chunk\n']);
        allowFinish.complete();
        final result = await pending;
        expect(result.succeeded, isTrue);
        expect(result.output, 'first-chunk\nsecond-chunk\n');
        expect(streamedChunks, ['first-chunk\n', 'second-chunk\n']);
        final runWrite = writes.singleWhere(
          (entry) => entry['type'] == 'run_command',
        );
        expect(runWrite['streamOutput'], isTrue);
        expect(runWrite['stdoutOnly'], isTrue);

        await stdoutController.close();
        await service.clearCache(914);
      });

      test('supportsWindowsRawRunCommand reflects hello capability', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 913);
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);
        when(() => controlSession.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          final response = {
            'id': request['id'],
            'type': 'window_list',
            'status': 'ok',
            'windows': const <Object?>[],
          };
          scheduleMicrotask(
            () => stdoutController.add(
              Uint8List.fromList(utf8.encode('${jsonEncode(response)}\n')),
            ),
          );
        });
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          _,
        ) async {
          scheduleMicrotask(
            () => stdoutController.add(
              Uint8List.fromList(
                utf8.encode(
                  '${jsonEncode({
                    'type': 'hello',
                    'status': 'ok',
                    'version': '0.1.289',
                    'capabilities': [monkeyMuxRunCommandOptionsCapability, monkeyMuxRunCommandWindowsRawCmdCapability],
                  })}\n',
                ),
              ),
            ),
          );
          return controlSession;
        });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        expect(
          await service.supportsWindowsRawRunCommand(session, 'work'),
          isTrue,
        );

        await stdoutController.close();
        await service.clearCache(913);
      });

      test(
        'a dropped control channel resyncs the same inbox subscription',
        () async {
          final client = MockSshClient();
          final session = _buildSession(client, connectionId: 88923);
          final installer = _MockMonkeyMuxInstaller();
          when(() => client.isClosed).thenReturn(false);
          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          final first = StreamController<Uint8List>();
          final reconnected = Completer<void>();
          final next = StreamController<Uint8List>(
            onListen: reconnected.complete,
          );
          final lost = Completer<void>();
          final original = _buildSilentControlSession(first);
          when(() => original.done).thenAnswer((_) => lost.future);
          final replacement = _buildSilentControlSession(next);
          var opens = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => ++opens == 1 ? original : replacement);

          void blocked(StreamController<Uint8List> channel, int index) {
            final frame = jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'windows': [
                if (index == 1) _fakeWindowJson,
                {
                  ..._fakeWindowJson,
                  'id': '@42',
                  'index': index,
                  'active': index == 0,
                  'programStatus': {'state': 'blocked', 'kind': 'question'},
                },
              ],
            });
            channel.add(Uint8List.fromList(utf8.encode('$frame\n')));
          }

          final service = MonkeyMuxService(installer: installer);
          final updates = <TmuxWindowChangeEvent>[];
          final inbox = service
              .watchWindowStatusChanges(session, 'work')
              .listen(updates.add);
          List<TmuxWindow> latest() =>
              (updates.last as TmuxWindowListEvent).windows;
          await pumpEventQueue();
          blocked(first, 1);
          await pumpEventQueue();
          expect(latest().last.index, 1);
          lost.complete();
          await pumpEventQueue();
          expect(updates.last, isA<TmuxWindowReloadEvent>());
          await reconnected.future.timeout(const Duration(seconds: 5));
          expect(opens, 2);
          expect(updates.last, isA<TmuxWindowReloadEvent>());
          blocked(next, 0);
          await pumpEventQueue();
          expect(latest().single.id, '@42');
          expect(latest().single.index, 0);
          expect(
            latest().single.programStatus?.state,
            TerminalProgramState.blocked,
          );
          verifyNever(() => replacement.write(any()));
          await inbox.cancel();
          await first.close();
          await next.close();
          await service.clearCache(session.connectionId);
        },
      );

      testWidgets('inbox shares a live channel without metadata probes and '
          'survives a delayed removal list', (tester) async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 88922);
        when(() => client.isClosed).thenReturn(false);
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        final output = StreamController<Uint8List>();
        final done = Completer<void>();
        final control = _buildSilentControlSession(output);
        when(() => control.done).thenAnswer((_) => done.future);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);
        void send(Map<String, Object?> frame) => output.add(
          Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')),
        );
        final writes = <String>[];
        when(() => control.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          writes.add(request['type']! as String);
          scheduleMicrotask(
            () => send({
              'id': request['id'],
              'type': 'command_output',
              'status': 'ok',
              'exitCode': 0,
              'data': '',
            }),
          );
        });
        final service = MonkeyMuxService(installer: installer);
        final status = <TmuxWindowChangeEvent>[];
        final inbox = service
            .watchWindowStatusChanges(session, 'work')
            .listen(status.add);
        await tester.pump();
        void list(int revision, List<String> ids) => send({
          'type': 'window_list',
          'status': 'ok',
          'orderRevision': revision,
          'windows': [
            for (var i = 0; i < ids.length; i++)
              {
                ..._fakeWindowJson,
                'id': ids[i],
                'index': i,
                'active': i == 0,
                if (ids[i] == '@42') ...{
                  'panePid': 42,
                  'programStatus': {'state': 'blocked', 'kind': 'permission'},
                },
              },
          ],
        });
        void remove(int revision, String id) => send({
          'type': 'window_removed',
          'status': 'ok',
          'orderRevision': revision,
          'window': {'id': id},
        });
        list(1, ['@1', '@2', '@3', '@42']);
        await tester.pump();
        await tester.pump(const Duration(seconds: 12));
        expect(writes, isEmpty);
        expect((status.last as TmuxWindowListEvent).windows.last.index, 3);

        // Two closes released their locks before broadcasting. The older
        // list will be rejected, leaving the newer list authoritative.
        remove(3, '@3');
        list(3, ['@1', '@42']);
        remove(2, '@2');
        list(2, ['@1', '@3', '@42']);
        await tester.pump();
        final survivor = (status.last as TmuxWindowListEvent).windows.last;
        expect(survivor.id, '@42');
        expect(survivor.index, 1);
        expect(survivor.programStatus?.state, TerminalProgramState.blocked);
        expect(writes, isEmpty);

        final badge = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        await tester.pump();
        expect(writes, ['run_command']);
        await tester.runAsync(badge.cancel);
        await tester.pump(const Duration(seconds: 30));
        expect(writes, ['run_command']);
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);

        // SSH stays connected but the workspace channel drops.
        done.complete();
        await tester.pump();
        expect(status.last, isA<TmuxWindowReloadEvent>());
        await tester.runAsync(() async {
          await inbox.cancel();
          await output.close();
        });

        // Returning to the inbox before the next list must not replay the
        // previous observer's blocked window from the layout cache.
        final next = StreamController<Uint8List>();
        final replacement = _buildSilentControlSession(next);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => replacement);
        final newStatus = <TmuxWindowChangeEvent>[];
        final reopened = service
            .watchWindowStatusChanges(session, 'work')
            .listen(newStatus.add);
        await tester.pump();
        expect(newStatus, isEmpty);
        next.add(
          Uint8List.fromList(
            utf8.encode(
              '${jsonEncode({
                'type': 'window_list',
                'status': 'ok',
                'orderRevision': 4,
                'windows': [_fakeWindowJson],
              })}\n',
            ),
          ),
        );
        await tester.pump();
        final fresh = (newStatus.single as TmuxWindowListEvent).windows.single;
        expect(fresh.id, '@1');
        expect(fresh.programStatus, isNull);
        await tester.runAsync(() async {
          await reopened.cancel();
          await next.close();
          await service.clearCache(session.connectionId);
        });
      });

      test('periodic probes pause while away or backgrounded and stop for idle agents', () {
        fakeAsync((async) {
          final level = UserEngagementMonitor.instance.level;
          final previous = level.value;
          addTearDown(() => level.value = previous);
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 907);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          final writes = <Map<String, Object?>>[];
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            writes.add(request);
            final response = jsonEncode({
              'id': request['id'],
              'type': 'window_list',
              'status': 'ok',
              'windows': [
                {
                  ..._fakeWindowJson,
                  'panePid': 42,
                  'lastActivityEpochSeconds': 10,
                },
              ],
            });
            scheduleMicrotask(
              () => stdoutController.add(
                Uint8List.fromList(utf8.encode('$response\n')),
              ),
            );
          });
          int probeCount() => writes
              .where((request) => request['type'] == 'run_command')
              .length;

          when(() => installer.ensureInstalled(session))
              .thenAnswer((_) async => _fakeInstallation);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);

          var backgrounded = true;
          var ticks = 0;
          final service = MonkeyMuxService(
            installer: installer,
            agentSessionMetadataPeriodicRefreshInterval: const Duration(
              seconds: 4,
            ),
            isAppBackgrounded: () {
              ticks++;
              return backgrounded;
            },
          )..watchWindowChanges(session, 'work');
          unawaited(service.listWindows(session, 'work'));
          async.flushMicrotasks();
          expect(probeCount(), 1);
          async.elapse(const Duration(seconds: 10));
          expect(probeCount(), 1);

          level.value = UserEngagement.away;
          backgrounded = false;
          final beforeAway = ticks;
          expect(beforeAway, greaterThan(0));
          async.elapse(const Duration(minutes: 10));
          expect(ticks, beforeAway);
          expect(probeCount(), 1);
          level.value = UserEngagement.watching;
          async.elapse(const Duration(seconds: 10));
          expect(probeCount(), greaterThan(1));

          async.elapse(const Duration(minutes: 3));
          final idleCount = probeCount();
          async.elapse(const Duration(minutes: 10));
          expect(probeCount(), idleCount);

          unawaited(service.clearCache(907));
          async.flushMicrotasks();
          unawaited(stdoutController.close());
          async.flushMicrotasks();
        });
      });

      for (final (name, platform, exitCode) in [
        ('a successful probe enriches windows', 'linux-amd64', 0),
        ('a failed probe exit is not parsed', 'linux-amd64', 1),
        ('a Windows helper never runs the POSIX probe', 'windows-amd64', 0),
      ]) {
        test('agent metadata: $name', () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 908);
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildSilentControlSession(stdoutController);
          var probes = 0;
          when(() => controlSession.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            final isProbe = request['type'] == 'run_command';
            if (isProbe) probes++;
            final response = jsonEncode({
              'id': request['id'],
              'status': 'ok',
              if (isProbe) ...{
                'type': 'command_output',
                'data': 'codex\x1fcodex-session\x1f501\x1f42\x1fmedium\x1f\n',
                'exitCode': exitCode,
              } else ...{
                'type': 'window_list',
                'windows': [
                  {..._fakeWindowJson, 'panePid': 42},
                ],
              },
            });
            scheduleMicrotask(
              () => stdoutController.add(
                Uint8List.fromList(utf8.encode('$response\n')),
              ),
            );
          });
          when(() => installer.ensureInstalled(session)).thenAnswer(
            (_) async => MonkeyMuxInstallation(
              executablePath: _fakeInstallation.executablePath,
              platform: platform,
              version: _fakeInstallation.version,
            ),
          );
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => controlSession);

          final service = MonkeyMuxService(installer: installer);
          final sessionIds = <String?>[];
          final subscription = service
              .watchWindowChanges(session, 'work')
              .listen((event) {
                if (event is TmuxWindowListEvent) {
                  sessionIds.addAll(
                    event.windows.map((w) => w.activeAgentSessionId),
                  );
                }
              });
          await service.listWindows(session, 'work');
          await pumpEventQueue();

          expect(probes, platform.startsWith('windows') ? 0 : 1);
          expect(
            sessionIds.contains('codex-session'),
            platform == 'linux-amd64' && exitCode == 0,
          );

          await subscription.cancel();
          await service.clearCache(908);
          await stdoutController.close();
        });
      }

      test('gives every queued control command a distinct id', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 904);
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildSilentControlSession(stdoutController);
        final requests = <Map<String, Object?>>[];

        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => controlSession);
        when(() => controlSession.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          requests.add(jsonDecode(utf8.decode(data)) as Map<String, Object?>);
        });

        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        )..watchWindowChanges(session, 'work');
        // Commands created in the same tick used to share a microsecond
        // timestamp id, so the second overwrote the first in the pending map and
        // the first caller never received a response.
        final windowList = service.listWindows(session, 'work');
        final panePath = service.currentPanePath(session, 'work');
        await pumpEventQueue();

        expect(requests, hasLength(2));
        expect(requests.first['id'], isNot(requests.last['id']));

        for (final request in requests) {
          _respondToWindowListRequest(
            stdoutController,
            request,
            terminalBracketedPasteMode: false,
          );
        }
        await windowList;
        await panePath;

        await stdoutController.close();
        await service.clearCache(904);
      });
    });

    group('MonkeyMux push control', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      test('only matching push replies acknowledge a targeted test and '
          'older helpers keep unregister pending', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client);
        final outputs = <StreamController<Uint8List>>[];
        late String Function(Object? type) helperError;
        Map<String, Object?>? success;
        // Each command runs in its own one-shot exec.
        SSHSession answeringControl() {
          final output = StreamController<Uint8List>();
          outputs.add(output);
          final control = _buildSilentControlSession(output);
          when(() => control.write(any())).thenAnswer((invocation) {
            final data = invocation.positionalArguments.single as List<int>;
            final request =
                jsonDecode(utf8.decode(data)) as Map<String, Object?>;
            final response = jsonEncode({
              'id': request['id'],
              ...?success,
              if (success == null) ...{
                'type': 'error',
                'status': 'error',
                'error': helperError(request['type']),
              },
            });
            scheduleMicrotask(
              () => output.add(Uint8List.fromList(utf8.encode('$response\n'))),
            );
          });
          return control;
        }

        when(
          () => installer.ensureInstalled(
            session,
            priority: SshExecPriority.normal,
          ),
        ).thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => answeringControl());
        final service = MonkeyMuxService(
          installer: installer,
          agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
        );
        addTearDown(() async {
          await service.clearCache(session.connectionId);
          for (final output in outputs) {
            await output.close();
          }
        });

        const digest = '16eb81459f6652d118873a16034f23fb';
        for (final (command, reply, value, expected) in [
          ('push_register', 'push_registered', digest, digest),
          ('push_test_targeted', 'push_test_result', digest, digest),
          ('push_test_targeted', 'push_registered', digest, null),
          ('push_register', 'push_test_result', digest, null),
          ('push_test_targeted', 'push_test_result', 'malformed', null),
          ('push_test_targeted', 'push_test_result', null, null),
        ]) {
          success = {
            'type': reply,
            'status': 'ok',
            'push': {'result': 'sent', 'testTarget': ?value},
          };
          final result = await service.runPushControl(session, 'work', {
            'type': command,
          });
          expect(result.testTarget, expected);
        }
        success = null;
        // A helper older than the registration file, then one without push.
        for (final error in <String Function(Object? type)>[
          (_) => 'push registrations were written by a newer MonkeyMux',
          (type) => 'unsupported command "$type"',
        ]) {
          helperError = error;
          for (final type in [
            'push_register',
            'push_test',
            'push_test_targeted',
          ]) {
            final result = await service.runPushControl(session, 'work', {
              'type': type,
            });
            expect((result.ok, result.unsupported), (false, true));
          }
          // Another session may run a newer helper that holds the
          // registration, so the unregister stays pending.
          final unregister = await service.runPushControl(session, 'work', {
            'type': 'push_unregister',
          });
          expect((unregister.ok, unregister.unsupported), (false, false));
        }
      });
    });

    group('MonkeyMuxService.detectedVersion', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      test('reads the running server version from the control hello', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 909);
        final commands = <String>[];
        when(() => installer.ensureInstalled(session))
            .thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.single as String);
              return _buildOutputSession(
                '{"type":"hello","status":"ok","version":"0.2.4",'
                '"capabilities":[]}\n',
              );
            });

        final service = MonkeyMuxService(installer: installer);
        expect(await service.detectedVersion(session, 'work'), '0.2.4');
        expect(await service.detectedVersion(session, '--existing'), '0.2.4');
        expect(commands, [
          "'/home/tester/.monkeyssh/bin/monkeymux' control --json 'work'",
          "'/home/tester/.monkeyssh/bin/monkeymux' control --json -- '--existing'",
        ]);
      });

      test(
        'counts native ACP windows from the initial control snapshot',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(client, connectionId: 917);
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
            (_) async => _buildOutputSession(
              '{"type":"hello","status":"ok","version":"0.2.4",'
              '"unrestoredWindowCount":2,'
              '"capabilities":["shutdown","acp-window-v1"]}\n'
              '{"type":"window_list","status":"ok","windows":['
              '{"id":"@1","index":0,"name":"Pi","active":true,'
              '"nativeAcpBridgeId":"0123456789abcdef0123456789abcdef",'
              '"nativeAcpProviderId":"builtin:pi-acp"},'
              '{"id":"@2","index":1,"name":"shell","active":false}]}\n',
            ),
          );

          final status = await MonkeyMuxService(installer: installer)
              .runningServerStatus(session, _fakeInstallation, 'work');

          expect(status, isNotNull);
          expect(status!.version, '0.2.4');
          expect(status.hasNativeAcpWindows, isTrue);
          expect(status.nativeAcpWindowCount, 1);
          expect(status.unrestoredWindowCount, 2);
        },
      );
    });

    group('MonkeyMuxService.runningServerStatusFromInstalledHelpers', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      for (final nativeAcp in [false, true]) {
        test('finds a matching helper path, native ACP=$nativeAcp', () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(
            client,
            connectionId: nativeAcp ? 919 : 918,
          );
          const helperPath =
              '/home/test user/.monkeyssh/bin/monkeymux/0.2.4/linux-amd64/monkeymux';
          final commands = <String>[];
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.single as String;
                commands.add(command);
                if (command.contains(r'"$helper" version')) {
                  return _buildOutputSession(
                    'Login banner\n__monkeymux_helper__:$helperPath\n',
                  );
                }
                return _buildOutputSession(
                  'Login banner\n'
                  '${jsonEncode({
                    "type": "hello",
                    "status": "ok",
                    "version": "0.2.4",
                    "capabilities": nativeAcp ? ["acp-window-v1"] : <String>[],
                  })}\n'
                  '{"type":"window_list","status":"ok","windows":['
                  '{"id":"@1","index":0,"name":"Pi","active":true,'
                  '"nativeAcpBridgeId":"0123456789abcdef0123456789abcdef"}]}\n',
                );
              });
          final status = await MonkeyMuxService(installer: installer)
              .runningServerStatusFromInstalledHelpers(session, 'work');

          expect(status?.version, '0.2.4');
          expect(status?.installation?.executablePath, helperPath);
          expect(status?.installation?.version, '0.2.4');
          expect(status?.installation?.platform, 'linux-amd64');
          expect(status?.installation?.installedDuringCall, isFalse);
          expect(status?.hasMatchingInstallation, isTrue);
          expect(status?.nativeAcpWindowCount, nativeAcp ? 1 : 0);
          expect(commands, hasLength(2));
          expect(
            commands.last,
            contains(r'''[ "$("$helper" version 2>/dev/null)" = '0.2.4' ]'''),
          );
          expect(
            commands.last,
            contains(r'''printf '__monkeymux_helper__:%s\n' "$helper"'''),
          );
          verifyNever(() => installer.ensureInstalled(session));
        });
      }
    });

    test('selects the server binary version rather than the first installed helper', () async {
      final home = await Directory.systemTemp.createTemp(
        'monkeymux selection ',
      );
      addTearDown(() => home.delete(recursive: true));
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 920);
      // Both helpers successfully open the same server socket. The matching
      // binary's packaging label deliberately differs from its actual version.
      final binaries = {'0.1.100': '0.1.100', '0.1.220': '0.1.221'};
      for (final entry in binaries.entries) {
        final helper = File(
          '${home.path}/.monkeyssh/bin/monkeymux/${entry.key}/linux-amd64/monkeymux',
        );
        await helper.parent.create(recursive: true);
        await helper.writeAsString(
          '#!/bin/sh\n'
          'if [ "\$1" = version ]; then printf "%s\\n" "${entry.value}"; '
          'else printf \'%s\\n\' \'{"type":"hello","status":"ok","version":"0.1.221","capabilities":[]}\'; fi\n',
        );
        final chmod = await Process.run('chmod', ['700', helper.path]);
        expect(chmod.exitCode, 0);
      }
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            final result = await Process.run(
              '/bin/sh',
              ['-c', command],
              environment: {'HOME': home.path, ...hostScriptShell},
            );
            expect(result.exitCode, 0);
            return _buildOutputSession(result.stdout as String);
          });

      final status = await MonkeyMuxService(installer: installer)
          .runningServerStatusFromInstalledHelpers(session, 'work');
      expect(status?.version, '0.1.221');
      expect(
        status?.installation?.executablePath,
        '${home.path}/.monkeyssh/bin/monkeymux/0.1.220/linux-amd64/monkeymux',
      );
      expect(status?.installation?.version, '0.1.221');
      expect(status?.hasMatchingInstallation, isTrue);
      verifyNever(() => installer.ensureInstalled(session));
    }, skip: Platform.isWindows);

    for (final selectionFails in [false, true]) {
      test(
        'keeps server status without a matching helper, selection error=$selectionFails',
        () async {
          final client = MockSshClient();
          final installer = _MockMonkeyMuxInstaller();
          final session = _buildSession(
            client,
            connectionId: selectionFails ? 922 : 921,
          );
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.single as String;
                if (command.contains(r'"$helper" version')) {
                  if (selectionFails) {
                    throw StateError('selection unavailable');
                  }
                  return _buildOutputSession('');
                }
                return _buildOutputSession(
                  '{"type":"hello","status":"ok","version":"0.1.221","capabilities":[]}\n',
                );
              });
          final status = await MonkeyMuxService(installer: installer)
              .runningServerStatusFromInstalledHelpers(session, 'work');
          expect(status?.version, '0.1.221');
          expect(status?.installation, isNull);
          expect(status?.hasMatchingInstallation, isFalse);
        },
      );
    }

    group('MonkeyMuxService.setHostOrchestratorMcp', () {
      setUpAll(() {
        registerFallbackValue(Uint8List(0));
        registerFallbackValue(SshExecPriority.normal);
      });

      for (final (version, expected) in [
        ('0.1.321', 'off'),
        ('0.1.322', 'unverified'),
      ]) {
        test(
          'a failed preference check safely uses $expected on $version',
          () async {
            final client = MockSshClient();
            final installer = _MockMonkeyMuxInstaller();
            final session = _buildSession(client, connectionId: 942);
            when(
              () => installer.ensureInstalled(
                session,
                priority: any(named: 'priority'),
              ),
            ).thenAnswer(
              (_) async => MonkeyMuxInstallation(
                executablePath: '/helper',
                platform: 'linux-amd64',
                version: version,
              ),
            );
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer((call) async {
                  final command = call.positionalArguments.single as String;
                  expect(command, endsWith('set-orchestrator-mcp $expected'));
                  return _buildOutputSession('', exitCode: 0);
                });
            expect(
              await MonkeyMuxService(installer: installer)
                  .setHostOrchestratorMcp(
                    session,
                    enabled: false,
                    unverified: true,
                  ),
              isTrue,
            );
          },
        );
      }

      test('discovers newest compatible installed helper when bundled install '
          'requires confirmation', () async {
        final home = await Directory.systemTemp.createTemp(
          'monkeymux orch helper ',
        );
        addTearDown(() => home.delete(recursive: true));
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 925);

        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenThrow(const MonkeyMuxInstallConfirmationRequiredException());

        // Install an older incompatible helper (0.1.290), two compatible
        // helpers (0.1.300 and 0.1.305), and a symlinked 0.1.310 that must
        // be ignored.
        final binaries = {
          '0.1.290': '0.1.290',
          '0.1.300': '0.1.300',
          '0.1.305': '0.1.305',
        };
        for (final entry in binaries.entries) {
          final helper = File(
            '${home.path}/.monkeyssh/bin/monkeymux/${entry.key}/linux-amd64/monkeymux',
          );
          await helper.parent.create(recursive: true);
          await helper.writeAsString(
            '#!/bin/sh\n'
            'if [ "\$1" = version ]; then printf "%s\\n" "${entry.value}"; '
            'exit 0; fi\n'
            'if [ "\$1" = set-orchestrator-mcp ]; then exit 0; fi\n'
            'exit 1\n',
          );
          final chmod = await Process.run('chmod', ['700', helper.path]);
          expect(chmod.exitCode, 0);
        }
        final symlinkDir = Directory(
          '${home.path}/.monkeyssh/bin/monkeymux/0.1.310/linux-amd64',
        );
        await symlinkDir.create(recursive: true);
        await Link('${symlinkDir.path}/monkeymux').create(
          '${home.path}/.monkeyssh/bin/monkeymux/0.1.305/linux-amd64/monkeymux',
        );

        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              commands.add(command);
              final result = await Process.run(
                '/bin/sh',
                ['-c', command],
                environment: {'HOME': home.path, ...hostScriptShell},
              );
              return _buildOutputSession(
                result.stdout as String,
                exitCode: result.exitCode,
              );
            });

        final updated = await MonkeyMuxService(installer: installer)
            .setHostOrchestratorMcp(session, enabled: false);

        expect(updated, isTrue);
        expect(commands, hasLength(2));
        expect(
          commands.last,
          "'${home.path}/.monkeyssh/bin/monkeymux/0.1.305/linux-amd64/monkeymux' "
          'set-orchestrator-mcp off',
        );
      }, skip: Platform.isWindows);

      test('returns false when bundled install requires confirmation and only '
          'incompatible helpers exist', () async {
        final home = await Directory.systemTemp.createTemp(
          'monkeymux orch old ',
        );
        addTearDown(() => home.delete(recursive: true));
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 926);

        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenThrow(const MonkeyMuxInstallConfirmationRequiredException());

        final helper = File(
          '${home.path}/.monkeyssh/bin/monkeymux/0.1.290/linux-amd64/monkeymux',
        );
        await helper.parent.create(recursive: true);
        await helper.writeAsString('#!/bin/sh\nprintf "0.1.290\\n"\n');
        expect((await Process.run('chmod', ['700', helper.path])).exitCode, 0);

        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              commands.add(command);
              final result = await Process.run(
                '/bin/sh',
                ['-c', command],
                environment: {'HOME': home.path, ...hostScriptShell},
              );
              return _buildOutputSession(
                result.stdout as String,
                exitCode: result.exitCode,
              );
            });

        final updated = await MonkeyMuxService(installer: installer)
            .setHostOrchestratorMcp(session, enabled: false);

        expect(updated, isFalse);
        expect(commands, hasLength(1));
        expect(commands.single, isNot(contains('set-orchestrator-mcp')));
      }, skip: Platform.isWindows);

      test('discovers compatible installed Windows helper when bundled install '
          'requires confirmation', () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 927);

        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenThrow(const MonkeyMuxInstallConfirmationRequiredException());

        const winOlder =
            r'C:\Users\dev user\.monkeyssh\bin\monkeymux\0.1.290\windows-amd64\aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\monkeymux.exe';
        const winCompat =
            r'C:\Users\dev user\.monkeyssh\bin\monkeymux\0.1.300\windows-amd64\bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\monkeymux.exe';
        const winNewer =
            r'C:\Users\dev user\.monkeyssh\bin\monkeymux\0.1.304\windows-amd64\cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\monkeymux.exe';
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              commands.add(command);
              if (commands.length == 1) {
                return _buildOutputSession(
                  '__monkeymux_orch_helper__:0.1.290\t$winOlder\n'
                  '__monkeymux_orch_helper__:0.1.300\t$winCompat\n'
                  '__monkeymux_orch_helper__:0.1.304\t$winNewer\n',
                  exitCode: 0,
                );
              }
              return _buildOutputSession('', exitCode: 0);
            });

        final updated = await MonkeyMuxService(installer: installer)
            .setHostOrchestratorMcp(session, enabled: false);

        expect(updated, isTrue);
        expect(commands, hasLength(2));
        expect(commands.first, startsWith('powershell '));
        expect(commands.last, 'pushd;& "$winNewer" set-orchestrator-mcp off');
      });
    });

    group('MonkeyMux window recovery', () {
      final token = 'a' * 24;
      const installation = MonkeyMuxInstallation(
        executablePath: '/tmp/monkey mux',
        platform: 'linux-amd64',
        version: '0.1.316',
      );

      test('probes only new helpers and ignores profile output', () async {
        final client = MockSshClient();
        final session = _buildSession(client, connectionId: 930);
        final service = MonkeyMuxService(installer: _MockMonkeyMuxInstaller());
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          commands.add(invocation.positionalArguments.single as String);
          return _buildOutputSession(
            'welcome\n{banner}\n{"token":"$token","windows":1,"agents":1, '
            '"preview":[{"name":"work","active":true,"tool":"claude"}]}\r\n',
          );
        });
        expect(
          await service.recoveryOffer(
            session,
            const MonkeyMuxInstallation(
              executablePath: '/tmp/monkeymux',
              platform: 'linux-amd64',
              version: '0.1.315',
            ),
            'work',
          ),
          isNull,
        );
        expect(commands, isEmpty);
        final offer = await service.recoveryOffer(
          session,
          installation,
          'my work',
        );
        expect(offer?.token, token);
        expect(offer?.windows, 1);
        expect(offer?.agents, 1);
        expect(offer?.nativeChats, 0);
        expect(offer?.preview.single, (
          name: 'work',
          active: true,
          tool: AgentLaunchTool.claudeCode,
        ));
        expect(commands.single, "'/tmp/monkey mux' recovery-info 'my work'");
      });

      test('reports native chats separately from CLI agents', () async {
        final client = MockSshClient();
        final session = _buildSession(client, connectionId: 931);
        final service = MonkeyMuxService(installer: _MockMonkeyMuxInstaller());
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _buildOutputSession(
            '{"token":"$token","windows":1,"agents":0,"nativeChats":1,'
            '"preview":[{"name":"chat","active":true,"tool":"codex"}]}\n',
          ),
        );
        final offer = await service.recoveryOffer(
          session,
          installation,
          'work',
        );
        expect(offer?.nativeChats, 1);
        expect(offer?.agents, 0);
      });

      test(
        'distinguishes no recovery from incomplete or invalid offers',
        () async {
          final client = MockSshClient();
          final session = _buildSession(client, connectionId: 931);
          final service = MonkeyMuxService(
            installer: _MockMonkeyMuxInstaller(),
          );
          const row = '"preview":[{"name":"work","active":true,"tool":""}]';
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => _buildOutputSession('null\n'));
          expect(
            await service.recoveryOffer(session, installation, 'work'),
            isNull,
          );
          for (final response in [
            '',
            'banner only',
            '{"token":"$token","windows":0,"agents":0,$row}',
            '{"token":"$token","windows":1,"agents":2,$row}',
            '{"token":"unsafe&","windows":1,"agents":0,$row}',
            '{"token":"$token","windows":1,"agents":0,"preview":[{}]}',
          ]) {
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer((_) async => _buildOutputSession(response));
            await expectLater(
              service.recoveryOffer(session, installation, 'work'),
              throwsA(isA<MonkeyMuxInstallException>()),
            );
          }
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenThrow(const SocketException('closed'));
          await expectLater(
            service.recoveryOffer(session, installation, 'work'),
            throwsA(isA<SocketException>()),
          );
          expect(
            () => buildMonkeyMuxAttachCommand(
              executablePath: 'monkeymux',
              sessionName: 'work',
              recovery: (token: 'unsafe&', restore: true),
              windows: true,
            ),
            throwsFormatException,
          );
        },
      );
    });

    group('MonkeyMuxService.installedHelperVersion', () {
      setUpAll(() => registerFallbackValue(Uint8List(0)));

      // `attach` restarts a running server only when its version differs from the
      // version compiled into the helper binary, so the binary — not the bundled
      // manifest label — decides whether an update would actually apply.
      test('reads the version the installed binary reports', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 910);
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.single as String);
              return _buildOutputSession('0.1.89\n');
            });

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(session, _fakeInstallation);

        expect(version, '0.1.89');
        expect(
          commands.single,
          "'/home/tester/.monkeyssh/bin/monkeymux' version",
        );
      });

      test('quotes the helper path for Windows remotes', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 911);
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.single as String);
              return _buildOutputSession('0.1.90\r\n');
            });

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(
              session,
              const MonkeyMuxInstallation(
                executablePath: r'C:\Program Files\mm\monkeymux.exe',
                platform: 'windows-amd64',
                version: '0.1.90',
              ),
            );

        expect(version, '0.1.90');
        // PowerShell needs the call operator before a quoted path, and cmd.exe
        // needs a command before that operator.
        expect(
          commands.single,
          r'pushd;& "C:\Program Files\mm\monkeymux.exe" version',
        );
      });

      test('skips login shell banner text before the version line', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 914);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _buildOutputSession(
            'Welcome to Ubuntu 24.04 LTS\n\nLast login: Mon Jul 20\n0.1.89\n',
          ),
        );

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(session, _fakeInstallation);

        expect(version, '0.1.89');
      });

      test('returns null when no line looks like a version', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 915);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _buildOutputSession('monkeymux: command not found\n'),
        );

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(session, _fakeInstallation);

        expect(version, isNull);
      });

      test('accepts a pre-release version suffix', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 916);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => _buildOutputSession('0.1.90-dev.3\n'));

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(session, _fakeInstallation);

        expect(version, '0.1.90-dev.3');
      });

      test('returns null when the probe fails', () async {
        final client = MockSshClient();
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 913);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenThrow(SSHStateError('channel closed'));

        final version = await MonkeyMuxService(installer: installer)
            .installedHelperVersion(session, _fakeInstallation);

        expect(version, isNull);
      });
    });

    group('control observer UTF-8 and closed-client resilience', () {
      setUpAll(() {
        registerFallbackValue(Uint8List(0));
        registerFallbackValue(SshExecPriority.normal);
      });

      test('survives invalid UTF-8 bytes on the control stream and keeps receiving events', () async {
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        final session = _buildSession(client, connectionId: 88901);
        final installer = _MockMonkeyMuxInstaller();
        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) async => _fakeInstallation);

        final stdoutController = StreamController<Uint8List>();
        addTearDown(stdoutController.close);
        final control = _buildRespondingControlSession(
          stdoutController,
          window: _fakeWindowJson,
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);

        final service = MonkeyMuxService(installer: installer);
        addTearDown(() => service.clearCache(88901));

        final events = <TmuxWindowChangeEvent>[];
        final sub = service
            .watchWindowChanges(session, 'work')
            .listen(events.add);
        addTearDown(sub.cancel);

        stdoutController
          ..add(
            Uint8List.fromList(
              utf8.encode(
                '${jsonEncode({'type': 'hello', 'status': 'ok', 'version': '0.1.240'})}\n',
              ),
            ),
          )
          // Inject invalid UTF-8 bytes before a valid window_list event.
          ..add(Uint8List.fromList([0xFF, 0xFE, 0x0A]))
          ..add(
            Uint8List.fromList(
              utf8.encode(
                '${jsonEncode({
                  'type': 'window_list',
                  'status': 'ok',
                  'windows': [_fakeWindowJson],
                })}\n',
              ),
            ),
          );
        await pumpEventQueue();

        expect(events, isNotEmpty);
        expect((events.last as TmuxWindowListEvent).windows.single.id, '@1');
      });

      test('a helper that exits at once is retried ever less often', () async {
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        final session = _buildSession(client, connectionId: 88904);
        final installer = _MockMonkeyMuxInstaller();
        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) async => _fakeInstallation);
        final ends = <Completer<void>>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final end = Completer<void>();
              ends.add(end);
              // The ninth connection works.
              if (ends.length < 9) end.complete();
              final control = _buildSilentControlSession(
                StreamController<Uint8List>(),
              );
              when(() => control.done).thenAnswer((_) => end.future);
              return control;
            });

        final backoff = {for (var i = 0; i < 5; i++) 250 << i};
        final waits = <int>[];
        var now = DateTime(2026);
        await runZoned(
          () => withClock(Clock(() => now), () async {
            final service = MonkeyMuxService(installer: installer);
            final sub = service
                .watchWindowChanges(session, 'work')
                .listen((_) {});
            await pumpEventQueue(times: 200);
            expect(ends, hasLength(9));
            expect(waits, [250, 500, 1000, 2000, 4000, 4000, 4000, 4000]);

            // Losing one that worked for a while is a new problem.
            now = now.add(const Duration(minutes: 1));
            ends.last.complete();
            await pumpEventQueue();
            expect(ends, hasLength(10));
            expect(waits.last, 250);
            await sub.cancel();
            await service.clearCache(88904);
          }),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (!backoff.contains(duration.inMilliseconds)) {
                return parent.createTimer(zone, duration, callback);
              }
              waits.add(duration.inMilliseconds);
              return parent.createTimer(zone, Duration.zero, callback);
            },
          ),
        );
      });

      test(
        'does not schedule a reconnect timer once the SSH client is closed',
        () async {
          final client = MockSshClient();
          var closed = false;
          when(() => client.isClosed).thenAnswer((_) => closed);
          final session = _buildSession(client, connectionId: 88902);
          final installer = _MockMonkeyMuxInstaller();
          when(
            () => installer.ensureInstalled(
              session,
              priority: any(named: 'priority'),
            ),
          ).thenAnswer((_) async => _fakeInstallation);

          final stdoutController = StreamController<Uint8List>();
          final done = Completer<void>();
          final control = _buildSilentControlSession(stdoutController);
          when(() => control.done).thenAnswer((_) => done.future);
          var executeCalls = 0;
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async {
                executeCalls++;
                return control;
              });

          final service = MonkeyMuxService(installer: installer);
          addTearDown(() => service.clearCache(88902));

          final sub = service
              .watchWindowChanges(session, 'work')
              .listen((_) {});
          addTearDown(sub.cancel);
          await pumpEventQueue();
          expect(executeCalls, 1);

          // Simulate SSH transport dying before control session finishes.
          closed = true;
          await stdoutController.close();
          done.complete();
          await Future<void>.delayed(const Duration(milliseconds: 400));

          expect(executeCalls, 1);
        },
      );

      for (final scenario in [
        'unchanged empty list',
        'removed window ID',
        'older order revision',
        'older state revision',
        'older omission followed by a newer live list',
        'new daemon',
      ]) {
        test('window reconciliation across connections: $scenario', () async {
          const old = '0123456789abcdef0123456789abcdef';
          const restored = 'fedcba9876543210fedcba9876543210';
          const first = 88904;
          const second = 88905;
          final connections = {first, second};
          final installer = _MockMonkeyMuxInstaller();
          final service = MonkeyMuxService(installer: installer);
          final outputs = <int, StreamController<Uint8List>>{};
          final tracker = MonkeyMuxWindowTracker(
            isListed: (_, id) =>
                MonkeyMuxService.cachedWindowForAcpBridge(
                  connections,
                  id,
                  includePrevious: true,
                ) !=
                null,
          );
          addTearDown(tracker.dispose);
          final states = <MonkeyMuxSessionWindowState>[];
          addTearDown(tracker.states.listen(states.add).cancel);
          for (final id in connections) {
            final client = MockSshClient();
            when(() => client.isClosed).thenReturn(false);
            final session = _buildSession(client, connectionId: id);
            when(
              () => installer.ensureInstalled(
                session,
                priority: any(named: 'priority'),
              ),
            ).thenAnswer((_) async => _fakeInstallation);
            final output = outputs[id] = StreamController<Uint8List>();
            final control = _buildSilentControlSession(output);
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer((_) async => control);
            addTearDown(() => service.clearCache(id));
            addTearDown(
              service.watchWindowChanges(session, 'work').listen((_) {}).cancel,
            );
          }
          await pumpEventQueue();

          Future<void> report(
            int connection, {
            String? bridge,
            int? revision,
            String server = 'daemon',
          }) async {
            final frame = jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'serverId': server,
              if (revision != null) ...{
                'orderRevision': scenario == 'older state revision'
                    ? 1
                    : revision,
                'stateRevision': revision,
              },
              'windows': [
                if (bridge != null)
                  {
                    ..._fakeWindowJson,
                    'id': '@1',
                    'index': 0,
                    'nativeAcpBridgeId': bridge,
                    if (bridge == restored) 'nativeAcpPreviousBridgeIds': [old],
                  },
              ],
            });
            outputs[connection]!.add(
              Uint8List.fromList(utf8.encode('$frame\n')),
            );
            await pumpEventQueue();
          }

          final listedOld = scenario == 'removed window ID';
          final unversioned = listedOld || scenario == 'unchanged empty list';
          if (unversioned) {
            await report(second, bridge: old);
            await report(first, bridge: listedOld ? old : null);
            await report(second, bridge: restored);
            expect(states, hasLength(3));
            await report(first);
            if (listedOld) {
              expect(states.last.closedWindowIds, {'@1'});
            } else {
              expect(
                states,
                hasLength(3),
                reason: 'no duplicate update for the UI',
              );
            }
          } else if (scenario ==
              'older omission followed by a newer live list') {
            await report(second, bridge: old, revision: 1);
            await report(first, revision: 2);
            await report(second, bridge: old, revision: 3);
          } else {
            await report(first, revision: 1);
            await report(second, bridge: old, revision: 2);
            await report(
              first,
              revision: 1,
              server: scenario == 'new daemon' ? 'next' : 'daemon',
            );
          }
          expect(states.expand((state) => state.closedBridgeIds), isEmpty);
          connections.remove(second);
          tracker.handleSessionEvent(
            const ActiveSessionDisconnectedEvent(
              hostId: 1,
              connectionId: second,
              explicit: false,
            ),
          );
          expect(
            states.expand((state) => state.closedBridgeIds),
            unorderedEquals([
              if (unversioned || scenario == 'new daemon') old,
              if (unversioned) restored,
            ]),
          );
        });
      }

      test('emits sessionWindowStates for initial lists, window_removed, and missing windows', () async {
        const bridge = '0123456789abcdef0123456789abcdef';
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        final session = _buildSession(client, connectionId: 88903);
        final installer = _MockMonkeyMuxInstaller();
        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) async => _fakeInstallation);

        final stdoutController = StreamController<Uint8List>();
        final control = _buildSilentControlSession(stdoutController);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);

        final service = MonkeyMuxService(installer: installer);
        addTearDown(() => service.clearCache(88903));

        final states = <MonkeyMuxSessionWindowState>[];
        final stateSub = MonkeyMuxService.sessionWindowStates.listen(
          states.add,
        );
        addTearDown(stateSub.cancel);
        final watchSub = service
            .watchWindowChanges(session, 'work')
            .listen((_) {});
        addTearDown(watchSub.cancel);
        await pumpEventQueue();

        void send(Map<String, Object?> payload) {
          stdoutController.add(
            Uint8List.fromList(utf8.encode('${jsonEncode(payload)}\n')),
          );
        }

        send({'type': 'hello', 'status': 'ok', 'serverId': 'source-daemon'});
        // Initial window list publishes the authoritative live set.
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {..._fakeWindowJson, 'id': '@1', 'index': 0},
            {
              ..._fakeWindowJson,
              'id': '@2',
              'index': 1,
              'nativeAcpBridgeId': bridge,
            },
          ],
        });
        await pumpEventQueue();
        expect(states, hasLength(1));
        expect(states.single.hostId, session.hostId);
        expect(states.single.connectionId, session.connectionId);
        expect(states.single.serverId, 'source-daemon');
        expect(states.single.sessionName, 'work');
        expect(states.single.liveWindowIds, {'@1', '@2'});
        expect(states.single.bridgeOwners, {bridge: bridge});
        expect(states.single.closedWindowIds, isEmpty);

        // Adding a new window emits the updated live set so retained closes
        // for reused window ids are pruned.
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {..._fakeWindowJson, 'id': '@1', 'index': 0},
            {
              ..._fakeWindowJson,
              'id': '@2',
              'index': 1,
              'nativeAcpBridgeId': bridge,
            },
            {..._fakeWindowJson, 'id': '@3', 'index': 2},
          ],
        });
        await pumpEventQueue();
        expect(states, hasLength(2));
        expect(states.last.liveWindowIds, {'@1', '@2', '@3'});
        expect(states.last.closedWindowIds, isEmpty);

        // An unchanged live window set does not emit again.
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {..._fakeWindowJson, 'id': '@1', 'index': 0},
            {
              ..._fakeWindowJson,
              'id': '@2',
              'index': 1,
              'nativeAcpBridgeId': bridge,
            },
            {..._fakeWindowJson, 'id': '@3', 'index': 2},
          ],
        });
        await pumpEventQueue();
        expect(states, hasLength(2));

        // window_removed reports the closed window and its cached bridge id.
        send({
          'type': 'window_removed',
          'status': 'ok',
          'window': {'id': '@2'},
        });
        await pumpEventQueue();
        expect(states, hasLength(3));
        expect(states.last.closedWindowIds, {'@2'});
        expect(states.last.closedBridgeIds, {bridge});
        expect(states.last.connectionId, session.connectionId);
        expect(states.last.serverId, 'source-daemon');

        // Subsequent window_list reports the reduced live set and removed id.
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {..._fakeWindowJson, 'id': '@1', 'index': 0},
            {..._fakeWindowJson, 'id': '@3', 'index': 1},
          ],
        });
        await pumpEventQueue();
        expect(states, hasLength(4));
        expect(states.last.liveWindowIds, {'@1', '@3'});
        expect(states.last.closedWindowIds, {'@2'});
        expect(states.last.closedBridgeIds, {bridge});

        // cachedWindowForAcpBridge resolves a cached native window, and
        // resetServerRuntime clears lastReportedLiveWindowIds so the
        // replacement server's first window list triggers a sweep.
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {
              ..._fakeWindowJson,
              'id': '@4',
              'index': 0,
              'nativeAcpBridgeId': bridge,
            },
          ],
        });
        await pumpEventQueue();
        expect(
          MonkeyMuxService.cachedWindowForAcpBridge([
            session.connectionId,
          ], bridge),
          (sessionName: 'work', windowId: '@4'),
        );

        // A restored chat can change both ids. It still owns the old bridge's
        // transcript until the manager has moved it to the new bridge.
        const replacement = 'fedcba9876543210fedcba9876543210';
        send({
          'type': 'window_list',
          'status': 'ok',
          'windows': [
            {
              ..._fakeWindowJson,
              'id': '@5',
              'index': 0,
              'nativeAcpBridgeId': replacement,
              'nativeAcpPreviousBridgeIds': [bridge],
            },
          ],
        });
        await pumpEventQueue();
        expect(states.last.closedWindowIds, {'@4'});
        expect(states.last.closedBridgeIds, isEmpty);
        expect(states.last.bridgeOwners, {
          bridge: replacement,
          replacement: replacement,
        });
        expect(
          MonkeyMuxService.cachedWindowForAcpBridge(
            [session.connectionId],
            bridge,
            includePrevious: true,
          ),
          (sessionName: 'work', windowId: '@5'),
        );

        final stdoutController2 = StreamController<Uint8List>();
        final control2 = _buildSilentControlSession(stdoutController2);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control2);
        final countBeforeReset = states.length;
        await service.resetServerRuntime(session.connectionId, 'work');
        await pumpEventQueue();
        stdoutController2.add(
          Uint8List.fromList(
            utf8.encode(
              '${jsonEncode({
                'type': 'window_list',
                'status': 'ok',
                'windows': [
                  {..._fakeWindowJson, 'id': '@1', 'index': 0},
                ],
              })}\n',
            ),
          ),
        );
        await pumpEventQueue();
        expect(states.length, countBeforeReset + 1);
        expect(states.last.liveWindowIds, {'@1'});
        expect(states.last.bridgeOwners, isEmpty);
      });

      test('parses worktreePath from window updates and active context', () async {
        final client = MockSshClient();
        when(() => client.isClosed).thenReturn(false);
        final installer = _MockMonkeyMuxInstaller();
        final session = _buildSession(client, connectionId: 88102);
        final service = MonkeyMuxService(installer: installer);
        final stdoutController = StreamController<Uint8List>();
        final control = _buildSilentControlSession(stdoutController);

        when(
          () => installer.ensureInstalled(
            session,
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) async => _fakeInstallation);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control);
        when(() => control.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as List<int>;
          final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
          if (request['type'] == 'query_active_context') {
            scheduleMicrotask(() {
              stdoutController.add(
                Uint8List.fromList(
                  utf8.encode(
                    '${jsonEncode({
                      'id': request['id'],
                      'type': 'active_context',
                      'status': 'ok',
                      'session': 'work',
                      'currentPath': '/home/dev/repo',
                      'worktreePath': '/home/dev/repo.worktrees/feat-x',
                      'worktreePaths': ['/home/dev/repo.worktrees/feat-x', '/home/dev/repo.worktrees/feat-y'],
                      'currentCommand': 'claude',
                    })}\n',
                  ),
                ),
              );
            });
          }
        });

        final events = <TmuxWindowChangeEvent>[];
        final sub = service
            .watchWindowChanges(session, 'work')
            .listen(events.add);
        addTearDown(() async {
          await sub.cancel();
          await stdoutController.close();
          await service.clearCache(session.connectionId);
        });
        await pumpEventQueue();

        void send(Map<String, Object?> frame) {
          stdoutController.add(
            Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')),
          );
        }

        send({
          'type': 'hello',
          'status': 'ok',
          'serverId': 'srv-wt',
          'version': '0.1.362',
          'capabilities': ['orchestrator-mcp-v1'],
        });
        send({
          'type': 'window_list',
          'status': 'ok',
          'serverId': 'srv-wt',
          'orderRevision': 1,
          'stateRevision': 1,
          'windows': [
            {
              ..._fakeWindowJson,
              'id': '@1',
              'index': 0,
              'currentPath': '/home/dev/repo',
              'worktreePath': '/home/dev/repo.worktrees/feat-x',
              'worktreePaths': [
                '/home/dev/repo.worktrees/feat-x',
                '/home/dev/repo.worktrees/feat-y',
              ],
            },
          ],
        });
        await pumpEventQueue();

        final listEvent = events.whereType<TmuxWindowListEvent>().last;
        final initialWindow = listEvent.windows.single;
        expect(initialWindow.currentPath, '/home/dev/repo');
        expect(initialWindow.worktreePath, '/home/dev/repo.worktrees/feat-x');
        expect(initialWindow.effectiveWorktreePaths, [
          '/home/dev/repo.worktrees/feat-x',
          '/home/dev/repo.worktrees/feat-y',
        ]);
        expect(initialWindow.copyWith(isActive: false).effectiveWorktreePaths, [
          '/home/dev/repo.worktrees/feat-x',
          '/home/dev/repo.worktrees/feat-y',
        ]);

        final paneContext = await service.currentPaneContext(session, 'work');
        expect(paneContext?.currentPath, '/home/dev/repo');
        expect(paneContext?.worktreePath, '/home/dev/repo.worktrees/feat-x');
        expect(paneContext?.effectiveWorktreePaths, [
          '/home/dev/repo.worktrees/feat-x',
          '/home/dev/repo.worktrees/feat-y',
        ]);
        expect(paneContext?.currentCommand, 'claude');

        send({
          'type': 'window_updated',
          'status': 'ok',
          'serverId': 'srv-wt',
          'orderRevision': 1,
          'stateRevision': 2,
          'window': {
            ..._fakeWindowJson,
            'id': '@1',
            'index': 0,
            'currentPath': '/home/dev/repo',
          },
        });
        await pumpEventQueue();

        final updatedWindow = switch (events.last) {
          final TmuxWindowSnapshotEvent event => event.window,
          final TmuxWindowListEvent event => event.windows.single,
          final other => fail('Unexpected window event: $other'),
        };
        expect(updatedWindow.worktreePath, isNull);
        expect(updatedWindow, isNot(equals(initialWindow)));
      });
    });
  });
}

class _MockExecSession extends Mock implements SSHSession {}

class _MockByteSink extends Mock implements StreamSink<Uint8List> {}

class _MockMonkeyMuxInstaller extends Mock
    implements MonkeyMuxInstallerService {}

/// What the bundled helper prints when no server runs workspace "work".
String _missingWorkspaceMessage() {
  final helper = File('remote/monkeymux/main.go').readAsStringSync();
  final message = RegExp(
    r'Errorf\("([^"]*%q is not running; attach before opening control)"',
  ).firstMatch(helper)!.group(1)!;
  return 'monkeymux: ${message.replaceAll('%q', '"work"')}\n';
}

const _fakeInstallation = MonkeyMuxInstallation(
  executablePath: '/home/tester/.monkeyssh/bin/monkeymux',
  platform: 'linux-amd64',
  version: '0.1.89',
);

const _fakeWindowJson = <String, Object?>{
  'id': '@1',
  'index': 0,
  'name': 'Codex',
  'active': true,
  'currentCommand': 'codex',
};

SshSession _buildSession(SSHClient client, {int connectionId = 1}) =>
    SshSession(
      connectionId: connectionId,
      hostId: 1,
      client: client,
      config: const SshConnectionConfig(
        hostname: 'example.com',
        port: 22,
        username: 'tester',
      ),
    );

/// Builds an exec session that emits [output] on stdout and then closes.
SSHSession _buildOutputSession(String output, {int? exitCode}) {
  final session = _MockExecSession();
  final stdinSink = _MockByteSink();
  when(stdinSink.close).thenAnswer((_) async {});
  when(() => session.stdout).thenAnswer(
    (_) => Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(output))),
  );
  when(() => session.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(() => session.done).thenAnswer((_) async {});
  when(() => session.stdin).thenAnswer((_) => stdinSink);
  when(() => session.exitCode).thenReturn(exitCode);
  when(session.close).thenAnswer((_) {});
  return session;
}

SSHSession _buildSilentControlSession(
  StreamController<Uint8List> stdoutController,
) {
  final session = _MockExecSession();
  final stdinSink = _MockByteSink();
  when(stdinSink.close).thenAnswer((_) async {});
  when(() => session.stdout).thenAnswer((_) => stdoutController.stream);
  when(() => session.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(() => session.done).thenAnswer((_) => Completer<void>().future);
  when(() => session.stdin).thenAnswer((_) => stdinSink);
  when(session.close).thenAnswer((_) {});
  when(() => session.write(any())).thenAnswer((_) {});
  return session;
}

/// A control connection that says hello as [version] and answers attach
/// queries with [attached] and everything else with a window list.
SSHSession _buildAttachStateControlSession(
  StreamController<Uint8List> stdoutController, {
  required String version,
  required bool attached,
  String? serverId,
}) {
  void send(Map<String, Object?> message) => stdoutController.add(
    Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')),
  );
  send({
    'type': 'hello',
    'status': 'ok',
    'version': version,
    'serverId': ?serverId,
  });
  final session = _buildSilentControlSession(stdoutController);
  when(() => session.write(any())).thenAnswer((invocation) {
    final data = invocation.positionalArguments.single as List<int>;
    final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
    scheduleMicrotask(
      () => send(
        request['type'] == 'query_attach_state'
            ? {
                'id': request['id'],
                'type': 'attach_state',
                'status': 'ok',
                'hasForegroundClient': attached,
              }
            : {
                'id': request['id'],
                'type': 'window_list',
                'status': 'ok',
                'windows': [_fakeWindowJson],
              },
      ),
    );
  });
  return session;
}

SSHSession _buildRespondingControlSession(
  StreamController<Uint8List> stdoutController, {
  required Map<String, Object?> window,
}) {
  final session = _buildSilentControlSession(stdoutController);
  when(() => session.write(any())).thenAnswer((invocation) {
    final data = invocation.positionalArguments.single as List<int>;
    final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
    final response = jsonEncode({
      'id': request['id'],
      'type': 'window_list',
      'status': 'ok',
      'windows': [window],
    });
    scheduleMicrotask(
      () =>
          stdoutController.add(Uint8List.fromList(utf8.encode('$response\n'))),
    );
  });
  return session;
}

void _respondToWindowListRequest(
  StreamController<Uint8List> stdoutController,
  Map<String, Object?> request, {
  required bool terminalBracketedPasteMode,
}) {
  final response = jsonEncode({
    'id': request['id'],
    'type': 'window_list',
    'status': 'ok',
    'windows': [
      {
        ..._fakeWindowJson,
        'terminalBracketedPasteMode': terminalBracketedPasteMode,
      },
    ],
  });
  stdoutController.add(Uint8List.fromList(utf8.encode('$response\n')));
}

void _respondToControlError(
  StreamController<Uint8List> stdoutController,
  Map<String, Object?> request,
) {
  final response = jsonEncode({
    'id': request['id'],
    'type': 'error',
    'status': 'error',
    'error': 'stale request failed',
  });
  stdoutController.add(Uint8List.fromList(utf8.encode('$response\n')));
}

/// A server whose control connections each say hello once, as the real
/// one does, and answer every request. While [failVisibility] is set it fails
/// client_visibility requests, and so it does the next [failNextVisibility]
/// of them; while [holdVisibility] is set it applies them
/// but holds their answers until [releaseHeld]. [requests] records each
/// client_visibility request's hidden flag with its connection's number, and
/// [hidden] the state the server applied last.
class _FakeVisibilityServer {
  _FakeVisibilityServer({required this.capabilities});

  final views = <String>[];
  bool failView = false;
  final paused = <bool>[];
  final paces = <Object?>[];
  final away = <bool>[];
  final titlesHidden = <bool>[];
  final titleHidden = <Object?>[];
  final presence = <Object?>[];

  final List<String> capabilities;
  final requests = <(int, bool)>[];
  final connections = <Completer<void>>[];
  final outputs = <StreamController<Uint8List>>[];
  final _held = <void Function()>[];
  bool failVisibility = false;
  int failNextVisibility = 0;
  bool holdVisibility = false;
  bool hidden = false;

  SSHSession connect() {
    final connection = connections.length;
    final done = Completer<void>();
    late final StreamController<Uint8List> output;
    void send(Object message) =>
        output.add(Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')));
    output = StreamController<Uint8List>(
      onListen: () => send({
        'type': 'hello',
        'status': 'ok',
        'version': '0.1.240',
        'capabilities': capabilities,
      }),
    );
    connections.add(done);
    outputs.add(output);
    final control = _buildSilentControlSession(output);
    when(() => control.done).thenAnswer((_) => done.future);
    when(() => control.write(any())).thenAnswer((invocation) {
      final data = invocation.positionalArguments.single as List<int>;
      final request = jsonDecode(utf8.decode(data)) as Map<String, Object?>;
      expect(request['type'], isNot('select_window'));
      if (request['type'] == 'view_acp_window') {
        views.add(request['bridgeId']! as String);
      }
      if (request['type'] == 'push_presence') presence.add(request['push']);
      final visibility = request['type'] == 'client_visibility';
      final fails =
          (visibility && (failVisibility || failNextVisibility > 0)) ||
          (request['type'] == 'view_acp_window' && failView);
      if (visibility) {
        paused.add(request['parsingPaused'] == true);
        paces.add(request['paceMs']);
        away.add(request['away'] == true);
        titlesHidden.add(request['titlesHidden'] == true);
        titleHidden.add(request['titleHiddenWindowId']);
        requests.add((connection, request['hidden'] == true));
        if (failNextVisibility > 0) failNextVisibility--;
        if (!fails) {
          hidden = request['hidden'] == true;
        }
      }
      void answer() => send(
        fails
            ? {'id': request['id'], 'type': 'error', 'error': 'boom'}
            : {
                'id': request['id'],
                'type': visibility ? 'client_visibility' : 'window_list',
                'status': 'ok',
                'windows': const <Object?>[],
              },
      );
      if (visibility && holdVisibility) {
        _held.add(answer);
      } else {
        scheduleMicrotask(answer);
      }
    });
    return control;
  }

  /// Answers the held requests, late.
  void releaseHeld() {
    for (final answer in _held) {
      answer();
    }
    _held.clear();
  }

  /// Sends an unsolicited event on the current connection, so the channel
  /// does not look silent.
  void sendEvent() => outputs.last.add(
    Uint8List.fromList(
      utf8.encode(
        '${jsonEncode({'type': 'window_removed', 'status': 'ok'})}\n',
      ),
    ),
  );

  void _broadcast(Object message) => outputs.last.add(
    Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')),
  );

  void sendWindows(List<Object> windows) =>
      _broadcast({'type': 'window_list', 'windows': windows});

  void sendWindow(Object window) =>
      _broadcast({'type': 'window_updated', 'window': window});

  /// Drops the current control connection, as a network blip does.
  void dropConnection() => connections.last.complete();
}
