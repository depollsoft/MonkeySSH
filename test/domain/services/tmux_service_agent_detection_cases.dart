import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart'
    show remoteProfilePathPrefix;
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/mocks.dart';

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

/// Registers tests from tmux_service_agent_detection_test.dart.
void registerDomainServicesTmuxServiceAgentDetectionTests() {
  group('tmux_service_agent_detection', () {
    group('parseTmuxPanePids', () {
      test('returns every valid unique pane process ID', () {
        expect(parseTmuxPanePids('42\n73\n42\ninvalid\n0\n'), {42, 73});
      });
    });

    group('buildAgentToolDetectionCommand', () {
      test('runs an interactive instance of the user\'s shell', () {
        // The whole point of the rewrite: invoke `\$SHELL -ic`, falling
        // back to /bin/sh, so PATH additions from ~/.zshrc / ~/.bashrc
        // are picked up. SSH exec channels otherwise only see login
        // profiles and miss tools like `claude` that npm-global users
        // expose from rc files.
        final command = buildAgentToolDetectionCommand();
        expect(command, contains(r'SH="${SHELL:-/bin/sh}"'));
        expect(command, contains(r'"$SH" -ic '));
      });

      test('includes Homebrew even when the exec PATH omits it', () {
        expect(buildAgentToolDetectionCommand(), contains('/opt/homebrew/bin'));
      });

      test(
        'finds Copilot outside the interactive PATH and ignores startup output',
        () async {
          final home = await Directory.systemTemp.createTemp('picker-');
          addTearDown(() => home.delete(recursive: true));
          final brew = Directory('${home.path}/opt/homebrew/bin')
            ..createSync(recursive: true);
          final custom = Directory('${home.path}/custom bin')..createSync();
          Link('${brew.path}/copilot').createSync('/bin/sh');
          Link('${custom.path}/claude').createSync('/bin/sh');
          Link('${brew.path}/claude').createSync('/bin/sh');
          final zsh = File('/bin/zsh').existsSync();
          final rc = File('${home.path}/${zsh ? '.zshrc' : '.bashrc'}');
          final command = buildAgentToolDetectionCommand().replaceAll(
            '/opt/homebrew/bin',
            brew.path,
          );
          Future<List<String>> probe(String startup) async {
            rc.writeAsStringSync(startup);
            final result = await Process.run(
              '/bin/sh',
              ['-c', 'set -eC; $command'],
              environment: {
                'HOME': home.path,
                'SHELL': zsh ? '/bin/zsh' : '/bin/bash',
                'PATH': '/usr/bin:/bin',
              },
              includeParentEnvironment: false,
            );
            expect(result.exitCode, 0, reason: '${result.stderr}');
            return const LineSplitter().convert(result.stdout as String);
          }

          final paths = await probe(
            r'export PATH="$HOME/custom bin:/usr/bin:/bin"'
            '\n'
            r'printf "/fake/codex\nwelcome"',
          );
          expect(paths, contains('${brew.path}/copilot'));
          expect(paths, contains('${custom.path}/claude'));
          expect(paths, isNot(contains('${brew.path}/claude')));
          expect(paths, isNot(contains('/fake/codex')));
          expect(await probe('exit 0'), contains('${brew.path}/copilot'));

          // Even with its stdout/stderr redirected this job inherits fd 3.
          final background = await probe(
            'sleep 5 >/dev/null 2>&1 &'
            '\n'
            r'export PATH="$HOME/custom bin:$PATH"',
          ).timeout(const Duration(seconds: 3));
          expect(background, contains('${custom.path}/claude'));
        },
        skip: Platform.isWindows,
      );

      test('login-only tool directories reach the picker, management and native chat', () async {
        final home = await Directory.systemTemp.createTemp('login-path-');
        addTearDown(() => home.delete(recursive: true));
        final bin = Directory('${home.path}/login bin')..createSync();
        final cli = '${bin.path}/copilot';
        Link(cli).createSync('/bin/sh');
        // Model /etc/zprofile without modifying the test machine. This
        // directory is deliberately absent from the standard fallbacks.
        final shell = File('${home.path}/zsh')
          ..writeAsStringSync(r'''
#!/bin/sh
[ "$1" = -lic ] || exit 1
export PATH="$HOME/login bin:$PATH"
exec /bin/sh -c "$2"
''');
        final chmod = await Process.run('chmod', ['+x', shell.path]);
        expect(chmod.exitCode, 0);
        Future<String> run(String command) async {
          final result = await Process.run(
            '/bin/sh',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'SHELL': shell.path,
              'PATH': '/usr/bin:/bin',
            },
            includeParentEnvironment: false,
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          return (result.stdout as String).trim();
        }

        expect(
          await run(
            buildAgentToolDetectionCommand(tool: AgentLaunchTool.copilotCli),
          ),
          contains(cli),
        );
        expect(await run('${remoteProfilePathPrefix}command -v copilot'), cli);
        final paths = parseMonkeyMuxAcpExecutableProbeOutput(
          await run(buildMonkeyMuxAcpExecutableProbeCommand({'copilot'})),
          {'copilot'},
        );
        expect(paths['copilot'], cli);
        final launch = buildMonkeyMuxAcpProviderCommand(const [
          '/bin/sh',
          '-c',
          'command -v copilot',
        ], isWindows: false);
        expect(await run(launch), cli);
      }, skip: Platform.isWindows);

      test('loops per-binary so it works on POSIX-strict shells (dash)', () {
        // dash and other strict POSIX shells reject `command -v a b c`
        // and print nothing; a per-binary loop avoids that pitfall.
        final command = buildAgentToolDetectionCommand();
        expect(command, contains('for c in '));
        expect(command, contains(r'command -v "$c"'));
      });

      test('queries every supported agent CLI', () {
        final command = buildAgentToolDetectionCommand();
        for (final tool in AgentLaunchTool.values) {
          expect(
            command,
            contains(tool.commandName),
            reason: 'detection command must look up ${tool.commandName}',
          );
        }
      });

      test('windows script queries every supported external agent CLI', () {
        final script = buildWindowsAgentToolDetectionScript();
        expect(script, contains('Get-Command -Name'));
        expect(script, contains('-CommandType Application,ExternalScript'));
        expect(script, contains(r'$__flOut'));
        for (final tool in AgentLaunchTool.values) {
          expect(
            script,
            contains("'${tool.commandName}'"),
            reason: 'Windows detection script must look up ${tool.commandName}',
          );
        }
      });

      test('windows script applies the profile PATH before probing', () {
        // Agent CLIs are normally installed via npm/bun or a Node version
        // manager (fnm, nvm-windows, volta), which add their shim directory to
        // PATH from a PowerShell profile. Remote scripts run with -NoProfile,
        // so without this the binaries are invisible even though an interactive
        // shell on the same host resolves them.
        final script = buildWindowsAgentToolDetectionScript();
        expect(script, contains(powerShellProfilePathPreamble));
        expect(script, contains(r'$PROFILE.CurrentUserCurrentHost'));
        // Profiles run in a child scope, so their helpers cannot clobber the
        // probe, and all of their output is discarded so it cannot be mistaken
        // for a resolved binary path.
        expect(script, contains(r'& $__flProfilePath *> $null'));
        expect(
          script.indexOf(powerShellProfilePathPreamble),
          lessThan(script.indexOf('Get-Command -Name')),
          reason: 'the profile PATH must be applied before binaries are probed',
        );
      });

      test('does not probe for the unsupported Gemini CLI', () {
        // Gemini CLI support was removed; the probe loop must not keep
        // querying its binary so a stale install is never reported.
        final command = buildAgentToolDetectionCommand();
        expect(command, isNot(contains('gemini')));
        final script = buildWindowsAgentToolDetectionScript();
        expect(script, isNot(contains('gemini')));
      });

      test('tolerates missing binaries without failing the outer shell', () {
        final command = buildAgentToolDetectionCommand();
        // 2>/dev/null suppresses noisy "not found" messages from rc files
        // and the inner shell; `|| true` keeps the exit status clean so
        // the SSH exec channel does not surface a misleading error.
        expect(command, contains('2>/dev/null'));
        expect(command, endsWith('|| true'));
      });
    });

    group('parseInstalledAgentTools', () {
      test('returns empty for empty input', () {
        expect(parseInstalledAgentTools(''), isEmpty);
        expect(parseInstalledAgentTools('   \n  \n'), isEmpty);
      });

      for (final (name, output, expected) in [
        (
          'parses absolute paths to known CLI binaries',
          '/opt/homebrew/bin/claude\n'
              '/usr/local/bin/codex\n',
          {AgentLaunchTool.claudeCode, AgentLaunchTool.codex},
        ),
        (
          'detects claude installed in ~/.local/bin (the regression case)',
          '/Users/depoll/.local/bin/claude\n',
          {AgentLaunchTool.claudeCode},
        ),
        (
          'parses Windows absolute paths and command shim extensions',
          r'C:\Users\demo\AppData\Roaming\npm\claude.ps1'
              '\n'
              'C:/Users/demo/AppData/Roaming/npm/copilot.cmd\n'
              r'C:\tools\codex.exe'
              '\n'
              r'\\server\share\opencode.bat'
              '\n',
          {
            AgentLaunchTool.claudeCode,
            AgentLaunchTool.copilotCli,
            AgentLaunchTool.codex,
            AgentLaunchTool.openCode,
          },
        ),
        (
          'ignores bare names (shell builtins, aliases, missing CLIs)',
          'claude\n'
              'claude.cmd\n'
              '/usr/local/bin/copilot\n'
              'codex: not found\n',
          {AgentLaunchTool.copilotCli},
        ),
        (
          'ignores unknown binaries',
          '/usr/bin/cat\n/usr/bin/grep\n/opt/bin/opencode\n',
          {AgentLaunchTool.openCode},
        ),
        (
          'ignores an installed Gemini CLI now that it is unsupported',
          '/opt/homebrew/bin/gemini\n'
              r'C:\Users\demo\AppData\Roaming\npm\gemini.cmd'
              '\n'
              '/usr/local/bin/claude\n',
          {AgentLaunchTool.claudeCode},
        ),
        (
          'handles all supported CLIs',
          '/b/claude\n'
              '/b/copilot\n'
              '/b/codex\n'
              '/b/opencode\n'
              '/b/antigravity\n'
              '/b/cursor-agent\n'
              '/b/pi\n'
              '/b/hermes\n'
              '/b/openclaw\n'
              '/b/grok\n'
              '/b/muse\n',
          AgentLaunchTool.values.toSet(),
        ),
        (
          'tolerates trailing whitespace and CRLF line endings',
          '/usr/local/bin/claude  \r\n/opt/bin/opencode\r\n',
          {AgentLaunchTool.claudeCode, AgentLaunchTool.openCode},
        ),
      ]) {
        test(name, () => expect(parseInstalledAgentTools(output), expected));
      }
    });

    group('agentToolForBinaryName', () {
      test('maps each command name back to its tool', () {
        for (final tool in AgentLaunchTool.values) {
          expect(agentToolForBinaryName(tool.commandName), tool);
        }
      });

      test('maps Windows command shim names back to their tools', () {
        expect(
          agentToolForBinaryName('copilot.cmd'),
          AgentLaunchTool.copilotCli,
        );
        expect(
          agentToolForBinaryName('claude.ps1'),
          AgentLaunchTool.claudeCode,
        );
        expect(agentToolForBinaryName('codex.exe'), AgentLaunchTool.codex);
      });

      test('returns null for unknown binaries', () {
        expect(agentToolForBinaryName('vim'), isNull);
        expect(agentToolForBinaryName(''), isNull);
      });

      test('returns null for the unsupported Gemini CLI', () {
        expect(agentToolForBinaryName('gemini'), isNull);
        expect(agentToolForBinaryName('gemini.cmd'), isNull);
        expect(agentToolForBinaryName('gemini-cli'), isNull);
      });

      test('recognizes Grok Build 2.0 agent-host binaries and ignores Grok cursor-agent aliases', () async {
        expect(agentToolForBinaryName('agent-host'), AgentLaunchTool.grokBuild);
        expect(
          agentToolForBinaryName('agent-host-2.0.13-macos-aarch64'),
          AgentLaunchTool.grokBuild,
        );
        expect(
          parseInstalledAgentTools(
            '/Users/dev/.grok/bin/grok\n'
            '/Users/dev/.grok/bin/cursor-agent\n',
          ),
          {AgentLaunchTool.grokBuild},
        );
        final windowsToolScript = buildWindowsAgentToolDetectionScript();
        expect(
          windowsToolScript,
          allOf(
            contains('function __flIsGrok'),
            contains('agent-host'),
            contains(
              r'Get-Command -Name $__flName -All -CommandType Application,ExternalScript',
            ),
            contains(r"$__flAlt=$__flCand -replace '\.ps1$',$__flExt"),
          ),
        );
        expect(
          buildCompactWindowsPowerShellCommand(windowsToolScript).length,
          lessThanOrEqualTo(8191),
        );
        expect(
          preferredInstalledAgentExecutable(
            AgentLaunchTool.cursorAgent,
            'C:/Users/dev/.grok/bin/cursor-agent.exe\n'
            'C:/Users/dev/.local/bin/cursor-agent.cmd\n',
          ),
          r'C:\Users\dev\.local\bin\cursor-agent.cmd',
        );

        if (!Platform.isWindows) {
          final root = Directory(
            (await Directory.systemTemp.createTemp('tmux-grok-alias-test-'))
                .resolveSymbolicLinksSync(),
          );
          addTearDown(() => root.delete(recursive: true));
          final localBin = Directory('${root.path}/.local/bin')
            ..createSync(recursive: true);
          final grokBin = Directory('${root.path}/.grok/bin')
            ..createSync(recursive: true);
          final agentHost = File('${grokBin.path}/agent-host')
            ..writeAsStringSync('#!/bin/sh\nexit 0\n');
          await Process.run('chmod', ['+x', agentHost.path]);
          Link('${grokBin.path}/grok').createSync(agentHost.path);
          Link('${grokBin.path}/cursor-agent').createSync(agentHost.path);
          Link('${localBin.path}/grok').createSync(agentHost.path);
          Link('${localBin.path}/cursor-agent').createSync(agentHost.path);

          final result = await Process.run(
            'bash',
            ['-c', buildAgentToolDetectionCommand()],
            environment: {
              'HOME': root.path,
              'PATH': '${localBin.path}:/usr/bin:/bin',
              'SHELL': '/bin/bash',
            },
            includeParentEnvironment: false,
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
          final detected = parseInstalledAgentTools(result.stdout as String);
          expect(detected, contains(AgentLaunchTool.grokBuild));
          expect(detected, isNot(contains(AgentLaunchTool.cursorAgent)));

          // When Grok's cursor-agent alias precedes a genuine Cursor binary on
          // PATH, detection continues searching later directories and preserves
          // the accepted absolute path for launches.
          Link('${localBin.path}/cursor-agent').deleteSync();
          final realCursor = File('${localBin.path}/cursor-agent')
            ..writeAsStringSync('#!/bin/sh\nexit 0\n');
          await Process.run('chmod', ['+x', realCursor.path]);
          final shells = [
            '/bin/bash',
            if (File('/bin/zsh').existsSync()) '/bin/zsh',
          ];
          for (final shell in shells) {
            final coexistResult = await Process.run(
              shell,
              ['-c', buildAgentToolDetectionCommand()],
              environment: {
                'HOME': root.path,
                'PATH': '${grokBin.path}:${localBin.path}:/usr/bin:/bin',
                'SHELL': shell,
              },
              includeParentEnvironment: false,
            );
            expect(
              coexistResult.exitCode,
              0,
              reason: '$shell: ${coexistResult.stderr}',
            );
            final coexistOutput = coexistResult.stdout as String;
            final coexistDetected = parseInstalledAgentTools(coexistOutput);
            expect(
              coexistDetected,
              containsAll([
                AgentLaunchTool.grokBuild,
                AgentLaunchTool.cursorAgent,
              ]),
              reason: shell,
            );
            expect(
              preferredInstalledAgentExecutable(
                AgentLaunchTool.cursorAgent,
                coexistOutput,
              ),
              '${localBin.path}/cursor-agent',
              reason: shell,
            );
          }

          // Verify the tmux active-session awk matcher classifies Grok
          // agent-host and .grok/bin/cursor-agent processes as grok rather than
          // cursor-agent while keeping genuine cursor-agent intact.
          final metadataCommand = buildAgentActiveSessionMetadataCommand(const {
            100,
          });
          final awkStart = metadataCommand.indexOf('awk -v panes=');
          final awkEnd = metadataCommand.indexOf("}')", awkStart) + 2;
          final awkSnippet = metadataCommand.substring(awkStart, awkEnd);
          final awkResult = await Process.run('sh', [
            '-c',
            '''
sep=\$(printf "\\037")
pane_pids="100"
ps_output='100 1 zsh -zsh
201 100 agent-host /home/dev/.grok/bin/cursor-agent --resume grok-1
202 100 agent-host-2.0. cursor-agent --resume grok-2
203 100 cursor-agent /home/dev/.grok/bin/cursor-agent --resume grok-3
204 100 cursor-agent /usr/local/bin/cursor-agent --resume cursor-1'
printf '%s\\n' "\$ps_output" | $awkSnippet
''',
          ]);
          expect(awkResult.exitCode, 0, reason: '${awkResult.stderr}');
          final rows = (awkResult.stdout as String)
              .trim()
              .split('\n')
              .map((line) => line.split('\x1f'))
              .toList();
          final toolByPid = {for (final row in rows) row[1]: row[2]};
          expect(toolByPid, {
            '201': 'grok',
            '202': 'grok',
            '203': 'grok',
            '204': 'cursor-agent',
          });
        }
      });
    });

    group('Copilot active session metadata', () {
      test(
        'command checks session metadata for agent descendants of pane PIDs',
        () {
          final command = buildAgentActiveSessionMetadataCommand(const {
            42,
            88,
          });

          expect(command, contains('pane_pids=\'42 88\''));
          expect(command, contains('unsetopt nomatch 2>/dev/null || true'));
          expect(command, contains('ps -eo pid=,ppid=,comm=,args='));
          expect(command, contains('flutty_lsof_session_match'));
          expect(command, contains('flutty_claude_session_title'));
          expect(command, contains('flutty_codex_session_title'));
          expect(command, contains('flutty_process_cwd'));
          expect(command, contains('flutty_process_start_epoch'));
          expect(command, contains('flutty_file_is_newer_than_process'));
          expect(command, contains('flutty_copilot_lock_match'));
          expect(command, contains('flutty_iso8601_epoch'));
          expect(command, contains('flutty_codex_index_resume_match'));
          expect(command, contains('flutty_codex_logs_resume_match'));
          expect(command, contains('flutty_codex_recent_session_match'));
          expect(command, contains('flutty_antigravity_recent_session_match'));
          expect(command, contains('flutty_antigravity_session_title'));
          expect(command, contains('customTitle'));
          expect(command, contains('thread_name'));
          expect(command, contains('summary'));
          expect(command, contains('.claude'));
          expect(command, contains('.codex'));
          expect(command, contains('CODEX_HOME'));
          expect(command, contains('.gemini/antigravity-cli'));
          expect(command, contains(r'find "$codex_home/sessions"'));
          expect(command, contains('session_index.jsonl'));
          expect(command, contains('logs_2.sqlite'));
          expect(command, contains(r'sqlite3 "$logs_db"'));
          expect(command, contains('thread_id'));
          expect(command, contains(r"process_uuid like 'pid:$pid:%'"));
          expect(command, contains('updated_at'));
          expect(
            command,
            contains(
              r'process_start_epoch=$(flutty_process_start_epoch "$pid")',
            ),
          );
          expect(command, contains(r'inuse."$pid".lock'));
          expect(command, contains('workspace.yaml'));
          expect(command, contains(r'[ -d "$state_dir" ]'));
          expect(command, isNot(contains('lock_rows=')));
          expect(command, isNot(contains('inuse.*.lock')));
          expect(
            command,
            isNot(contains('.copilot/session-state/*/inuse.*.lock')),
          );
          expect(command, contains(r'ps -p "$pid" -o etime='));
          expect(command, isNot(contains('exit 0')));
        },
      );

      test('Claude titles prefer a rename, then the generated title', () async {
        final directory = await Directory.systemTemp.createTemp(
          'monkeyssh-claude-title-test-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final session = File('${directory.path}/session.jsonl');
        final command = buildAgentActiveSessionMetadataCommand(const {42});
        // Run only the probe's title helpers against a sample session file.
        final helpers = command.substring(
          command.indexOf('flutty_json_string_field_from_stdin() {'),
          command.indexOf('flutty_codex_session_title() {'),
        );
        Future<String> title() async {
          final result = await Process.run('/bin/sh', [
            '-c',
            '$helpers\nflutty_claude_session_title "\$1"',
            'probe',
            session.path,
          ]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          return (result.stdout as String).trim();
        }

        await session.writeAsString(
          '{"type":"user","message":{"role":"user","content":"First ask"}}\n'
          '{"type":"last-prompt","lastPrompt":"Latest ask"}\n',
        );
        expect(await title(), 'Latest ask');
        await session.writeAsString(
          '{"type":"ai-title","aiTitle":"Generated title"}\n',
          mode: FileMode.append,
        );
        expect(await title(), 'Generated title');
        await session.writeAsString(
          '{"type":"custom-title","customTitle":"Renamed"}\n',
          mode: FileMode.append,
        );
        expect(await title(), 'Renamed');
      }, skip: Platform.isWindows ? 'Requires a POSIX shell.' : false);

      test(
        'Codex titles fall back to the first prompt in either format',
        () async {
          final home = await Directory.systemTemp.createTemp(
            'monkeyssh-codex-title-test-',
          );
          addTearDown(() => home.delete(recursive: true));
          await Directory('${home.path}/.codex').create();
          final rollout = File('${home.path}/rollout.jsonl');
          final command = buildAgentActiveSessionMetadataCommand(const {42});
          // Run only the probe's title helpers against a sample rollout.
          final helpers = command.substring(
            command.indexOf('flutty_json_string_field_from_stdin() {'),
            command.indexOf('flutty_process_cwd() {'),
          );
          Future<String> title() async {
            final result = await Process.run('/bin/sh', [
              '-c',
              'home=\$2\n$helpers\nflutty_codex_session_title "\$1" thread-1',
              'probe',
              rollout.path,
              home.path,
            ]);
            expect(result.exitCode, 0, reason: '${result.stderr}');
            return (result.stdout as String).trim();
          }

          // Codex before 0.160 logged each prompt as an event.
          await rollout.writeAsString(
            '{"type":"session_meta","payload":{"id":"thread-1"}}\n'
            '{"type":"event_msg","payload":{"type":"user_message",'
            r'"message":"<div> is \"flaky\""}}'
            '\n',
          );
          // An event is always the user's prompt, even when it starts with
          // markup.
          expect(await title(), '<div> is "flaky"');

          // Codex 0.160 logs only user messages, after injected context.
          await rollout.writeAsString(
            [
              '{"type":"session_meta","payload":{"id":"thread-1"}}',
              '{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"Developer text"}]}}',
              r'{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /work\n\"quoted\" rules"},{"type":"input_text","text":"<environment_context>\n</environment_context>"}]}}',
              r'{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1]>"},{"type":"input_image","image_url":"data:"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"\n  <div> breaks the layout"}]}}',
              '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Second prompt"}]}}',
              '',
            ].join('\n'),
          );
          expect(await title(), '<div> breaks the layout');

          // A thread name wins over either prompt.
          await File('${home.path}/.codex/session_index.jsonl')
              .writeAsString('{"id":"thread-1","thread_name":"Retry loop"}\n');
          expect(await title(), 'Retry loop');
        },
        skip: Platform.isWindows ? 'Requires a POSIX shell.' : false,
      );

      test('ignores stale Copilot locks when a pane PID is reused', () async {
        final home = await Directory.systemTemp.createTemp(
          'monkeyssh-copilot-lock-test-',
        );
        addTearDown(() => home.delete(recursive: true));
        final fakeBin = await Directory('${home.path}/bin')
            .create(recursive: true);
        final fakePs = File('${fakeBin.path}/ps');
        await fakePs.writeAsString(
          [
            '#!/bin/sh',
            r'case "$*" in',
            '  "-eo pid=,ppid=,comm=,args=")',
            r"    printf '%s\n' '42 1 zsh zsh' '501 42 copilot /opt/copilot'",
            '    ;;',
            '  "-p 501 -o etime=")',
            r"    printf '00:10\n'",
            '    ;;',
            'esac',
            '',
          ].join('\n'),
        );
        final fakeStat = File('${fakeBin.path}/stat');
        await fakeStat.writeAsString(
          [
            '#!/bin/sh',
            r'case "$1" in',
            '  -f)',
            r"    printf 'GNU stat filesystem output\n'",
            '    exit 1',
            '    ;;',
            '  -c)',
            r'    case "$3" in',
            r"      *aaa-stale*) printf '1\n' ;;",
            '      *) date +%s ;;',
            '    esac',
            '    ;;',
            'esac',
            '',
          ].join('\n'),
        );
        final chmod = await Process.run('chmod', [
          '+x',
          fakePs.path,
          fakeStat.path,
        ]);
        expect(chmod.exitCode, 0, reason: chmod.stderr as String?);

        final stateDirectory = Directory('${home.path}/.copilot/session-state');
        final staleSession = await Directory('${stateDirectory.path}/aaa-stale')
            .create(recursive: true);
        await File('${staleSession.path}/workspace.yaml')
            .writeAsString('summary: Different Copilot session\n');
        final staleLock = File('${staleSession.path}/inuse.501.lock');
        await staleLock.writeAsString('501');
        await staleLock.setLastModified(
          DateTime.now().subtract(const Duration(minutes: 10)),
        );

        final command = buildAgentActiveSessionMetadataCommand(const {42});
        Future<ProcessResult> runProbe() => Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': '${fakeBin.path}:/usr/bin:/bin',
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );

        final staleResult = await runProbe();
        expect(staleResult.exitCode, 0, reason: staleResult.stderr as String?);
        expect(
          parseAgentActiveSessionMetadataOutput(
            staleResult.stdout as String,
            const {42},
          ),
          isEmpty,
        );

        final currentSession = await Directory(
          '${stateDirectory.path}/zzz-current',
        ).create(recursive: true);
        await File('${currentSession.path}/workspace.yaml')
            .writeAsString('summary: Current Copilot session\n');
        await File('${currentSession.path}/inuse.501.lock')
            .writeAsString('501');

        final currentResult = await runProbe();
        expect(
          currentResult.exitCode,
          0,
          reason: currentResult.stderr as String?,
        );
        final metadata = parseAgentActiveSessionMetadataOutput(
          currentResult.stdout as String,
          const {42},
        );
        expect(metadata[42]?.sessionId, 'zzz-current');
        expect(metadata[42]?.title, 'Current Copilot session');
      }, skip: Platform.isWindows ? 'Requires a POSIX shell.' : false);

      test('command no longer identifies or resolves Gemini CLI sessions', () {
        final command = buildAgentActiveSessionMetadataCommand(const {42});

        // Process classification must not map a gemini process to a tool.
        expect(command, isNot(contains('tool = "gemini"')));
        // Gemini chat storage must not be scanned or matched via lsof.
        expect(command, isNot(contains('flutty_gemini_session_title')));
        expect(command, isNot(contains('flutty_gemini_session_id')));
        expect(command, isNot(contains('flutty_gemini_file_line')));
        expect(command, isNot(contains('flutty_gemini_recent_session_match')));
        expect(command, isNot(contains('.gemini/tmp')));
        expect(command, isNot(contains('gemini:*/')));
        // Gemini must not participate in the --resume fallback either.
        expect(command, isNot(contains('claude|copilot|gemini)')));
        expect(command, isNot(contains('gemini)')));
        expect(command, startsWith(': __flutty_active_session_metadata__\n'));
        expect(command, contains('claude) session_id='));
        expect(command, contains('copilot) session_id='));
        // Antigravity still stores its state under ~/.gemini.
        expect(command, contains('.gemini/antigravity-cli/history.jsonl'));
        expect(command, contains('.gemini/antigravity-cli/annotations'));
      });

      test('identifies Antigravity by its presence lock and keeps its title', () async {
        final home = await Directory.systemTemp.createTemp(
          'monkeyssh-antigravity-probe-test-',
        );
        addTearDown(() => home.delete(recursive: true));
        const conversation = '44444444-4444-4444-8444-444444444444';
        final root = '${home.path}/.gemini/antigravity-cli';
        await Directory('$root/annotations').create(recursive: true);
        final fakeBin = await Directory('${home.path}/bin')
            .create(recursive: true);
        final fakePs = File('${fakeBin.path}/ps');
        await fakePs.writeAsString(
          [
            '#!/bin/sh',
            r'case "$*" in',
            '  "-eo pid=,ppid=,comm=,args=")',
            r"    printf '%s\n' '42 1 zsh zsh' '501 42 agy agy --dangerously-skip-permissions'",
            '    ;;',
            'esac',
            '',
          ].join('\n'),
        );
        final fakeLsof = File('${fakeBin.path}/lsof');
        await fakeLsof.writeAsString(
          [
            '#!/bin/sh',
            r"printf 'p501\n'",
            "printf 'n%s\\n' \"\$HOME/.gemini/antigravity-cli/presence/$conversation.lock\"",
            '',
          ].join('\n'),
        );
        final chmod = await Process.run('chmod', [
          '+x',
          fakePs.path,
          fakeLsof.path,
        ]);
        expect(chmod.exitCode, 0, reason: chmod.stderr as String?);
        await File('$root/history.jsonl').writeAsString(
          [
            for (final display in ['/model', ' /model', '\t/model', '   '])
              jsonEncode({'display': display, 'conversationId': conversation}),
            '{"display":"\\u0020/model","conversationId":"$conversation"}',
            '{"display":"\\u002fmodel","conversationId":"$conversation"}',
            for (final display in ['Fix the flaky CI job', 'Continue'])
              jsonEncode({'display': display, 'conversationId': conversation}),
          ].join('\n'),
        );

        final command = buildAgentActiveSessionMetadataCommand(const {42});
        Future<
          ({
            AgentLaunchTool tool,
            String sessionId,
            int? processPid,
            String? title,
            AgentSessionConfidence confidence,
            TmuxAgentLaunchProfile? launchProfile,
          })?
        >
        probe() async {
          final result = await Process.run(
            '/bin/sh',
            ['-c', command],
            environment: {
              'HOME': home.path,
              'PATH': '${fakeBin.path}:/usr/bin:/bin',
              ...hostScriptShell,
            },
            includeParentEnvironment: false,
          );
          expect(result.exitCode, 0, reason: result.stderr as String?);
          return parseAgentActiveSessionMetadataOutput(
            result.stdout as String,
            const {42},
          )[42];
        }

        // Before agy titles the conversation, its first prompt names it
        // rather than whatever was typed last.
        var metadata = await probe();
        expect(metadata?.tool, AgentLaunchTool.antigravity);
        expect(metadata?.sessionId, conversation);
        expect(metadata?.confidence, AgentSessionConfidence.high);
        expect(metadata?.title, 'Fix the flaky CI job');

        await File('$root/annotations/$conversation.pbtxt')
            .writeAsString(r'title:"Investigate C:\\temp"  plan_execute:true');
        metadata = await probe();
        expect(metadata?.title, r'Investigate C:\temp');

        await File('$root/annotations/$conversation.pbtxt')
            .writeAsString(r'title:"Fix\nCI"  plan_execute:true');
        metadata = await probe();
        expect(metadata?.title, 'Fix CI');

        await File('$root/annotations/$conversation.pbtxt')
            .writeAsString(r'title:"Stabilize \"CI\""  plan_execute:true');
        metadata = await probe();
        expect(metadata?.title, 'Stabilize "CI"');

        await fakeLsof.writeAsString('#!/bin/sh\nexit 0\n');
        await fakePs.writeAsString(
          [
            '#!/bin/sh',
            r'case "$*" in',
            '  "-eo pid=,ppid=,comm=,args=")',
            "    printf '%s\\n' '42 1 zsh zsh' \"501 42 agy agy --conversation '$conversation'\"",
            '    ;;',
            'esac',
            '',
          ].join('\n'),
        );
        metadata = await probe();
        expect(metadata?.sessionId, conversation);
        expect(metadata?.confidence, AgentSessionConfidence.medium);
        expect(metadata?.title, 'Stabilize "CI"');

        // Without a presence lock or explicit --conversation flag, falling back
        // to workspace history is a low-confidence guess.
        await File('$root/history.jsonl').writeAsString(
          '${jsonEncode({'display': 'Workspace fallback', 'conversationId': conversation, 'workspace': '/workspace'})}\n',
        );
        await fakeLsof.writeAsString(
          [
            '#!/bin/sh',
            r'for arg in "$@"; do',
            r'  if [ "$arg" = cwd ]; then',
            r"    printf 'n/workspace\n'",
            '    exit 0',
            '  fi',
            'done',
            'exit 0',
            '',
          ].join('\n'),
        );
        await fakePs.writeAsString(
          [
            '#!/bin/sh',
            r'case "$*" in',
            '  "-eo pid=,ppid=,comm=,args=")',
            r"    printf '%s\n' '42 1 zsh zsh' '501 42 agy agy'",
            '    ;;',
            '  *"-o etime="*)',
            '    echo 00:10',
            '    ;;',
            'esac',
            '',
          ].join('\n'),
        );
        metadata = await probe();
        expect(metadata?.sessionId, conversation);
        expect(metadata?.confidence, AgentSessionConfidence.low);
      }, skip: Platform.isWindows ? 'Requires a POSIX shell.' : false);

      test('parses live session titles by matched pane PID', () {
        const sep = tmuxWindowFieldSeparator;

        final metadata = parseAgentActiveSessionMetadataOutput(
          'copilot${sep}session-1${sep}50122${sep}42${sep}medium${sep}User named Copilot session\n'
          'copilot${sep}session-2${sep}99999${sep}77${sep}medium$sep\n',
          const {42, 88},
        );

        expect(metadata.keys, [42]);
        expect(metadata[42]?.tool, AgentLaunchTool.copilotCli);
        expect(metadata[42]?.sessionId, 'session-1');
        expect(metadata[42]?.title, 'User named Copilot session');
      });

      test('parses live metadata for every supported agent tool', () {
        const sep = tmuxWindowFieldSeparator;

        final metadata = parseAgentActiveSessionMetadataOutput(
          'claude${sep}claude-1${sep}501${sep}42${sep}medium$sep\n'
          'codex${sep}codex-1${sep}502${sep}43${sep}medium$sep\n'
          'opencode${sep}opencode-1${sep}504${sep}45${sep}medium$sep\n'
          'antigravity${sep}antigravity-1${sep}506${sep}47${sep}medium${sep}Anti Title\n'
          'copilot${sep}copilot-1${sep}505${sep}46${sep}medium${sep}Title\n',
          const {42, 43, 45, 46, 47},
        );

        expect(metadata[42]?.tool, AgentLaunchTool.claudeCode);
        expect(metadata[43]?.tool, AgentLaunchTool.codex);
        expect(metadata[45]?.tool, AgentLaunchTool.openCode);
        expect(metadata[46]?.tool, AgentLaunchTool.copilotCli);
        expect(metadata[46]?.title, 'Title');
        expect(metadata[46]?.confidence, AgentSessionConfidence.medium);
        expect(metadata[47]?.tool, AgentLaunchTool.antigravity);
        expect(metadata[47]?.sessionId, 'antigravity-1');
        expect(metadata[47]?.title, 'Anti Title');
      });

      test('drops Gemini rows from live metadata output', () {
        const sep = tmuxWindowFieldSeparator;

        final metadata = parseAgentActiveSessionMetadataOutput(
          'gemini${sep}gemini-1${sep}503${sep}44${sep}medium${sep}Gemini title\n'
          'claude${sep}claude-1${sep}501${sep}42${sep}medium$sep\n',
          const {42, 44},
        );

        expect(metadata.keys, [42]);
        expect(metadata[42]?.tool, AgentLaunchTool.claudeCode);
      });

      test(
        'prefers higher confidence when multiple matches exist for a pane',
        () {
          const sep = tmuxWindowFieldSeparator;

          final metadata = parseAgentActiveSessionMetadataOutput(
            'claude${sep}inferred${sep}501${sep}42${sep}medium$sep\n'
            'claude${sep}explicit${sep}502${sep}42${sep}high$sep\n',
            const {42},
          );

          expect(metadata[42]?.sessionId, 'explicit');
          expect(metadata[42]?.confidence, AgentSessionConfidence.high);
        },
      );

      test('does not force refresh when only a Copilot tmux title changes', () {
        const existing = TmuxWindow(
          index: 1,
          id: '@7',
          panePid: 42,
          name: 'Old title',
          isActive: true,
          currentCommand: 'copilot',
          paneTitle: 'Old title',
        );
        const updated = TmuxWindow(
          index: 1,
          id: '@7',
          panePid: 42,
          name: 'New title',
          isActive: true,
          currentCommand: 'copilot',
          paneTitle: 'New title',
        );

        expect(
          shouldForceAgentSessionMetadataRefreshForSnapshot(const [
            existing,
          ], updated),
          isFalse,
        );
      });

      test('forces refresh when the Copilot pane process changes', () {
        const existing = TmuxWindow(
          index: 1,
          id: '@7',
          panePid: 42,
          name: 'Current title',
          isActive: true,
          currentCommand: 'copilot',
          paneTitle: 'Current title',
        );
        const updated = TmuxWindow(
          index: 1,
          id: '@7',
          panePid: 99,
          name: 'Current title',
          isActive: true,
          currentCommand: 'copilot',
          paneTitle: 'Current title',
        );

        expect(
          shouldForceAgentSessionMetadataRefreshForSnapshot(const [
            existing,
          ], updated),
          isTrue,
        );
      });

      test('does not force refresh for unchanged Copilot snapshots', () {
        const existing = TmuxWindow(
          index: 1,
          id: '@7',
          panePid: 42,
          name: 'Current title',
          isActive: true,
          currentCommand: 'copilot',
          paneTitle: 'Current title',
        );

        expect(
          shouldForceAgentSessionMetadataRefreshForSnapshot(const [
            existing,
          ], existing),
          isFalse,
        );
      });
    });

    group('detectInstalledAgentTools over MonkeyMux', () {
      setUpAll(() {
        registerFallbackValue(SshExecPriority.normal);
      });

      test('uses MonkeyMux control channel on Windows without opening an SSH exec channel', () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        final session =
            SshSession(
                connectionId: 881,
                hostId: 1,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'win.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'main';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(881));

        when(
          () => monkeyMux.runClientCommand(
            session,
            'main',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer(
          (_) async => const TerminalClientCommandResult(
            output:
                'C:\\Users\\dev\\.local\\bin\\claude.exe\n'
                'C:\\Program Files\\nodejs\\codex.cmd\n',
            exitCode: 0,
          ),
        );

        final tools = await service.detectInstalledAgentTools(session);

        expect(tools, {AgentLaunchTool.claudeCode, AgentLaunchTool.codex});
        verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
        verify(
          () => monkeyMux.runClientCommand(
            session,
            'main',
            any(that: startsWith('powershell ')),
          ),
        ).called(1);
      });

      test(
        'wraps POSIX detection command with login profile over MonkeyMux',
        () async {
          final client = MockSshClient();
          final session =
              SshSession(
                  connectionId: 882,
                  hostId: 2,
                  client: client,
                  config: const SshConnectionConfig(
                    hostname: 'unix.example.com',
                    port: 22,
                    username: 'dev',
                  ),
                )
                ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
                ..remoteMuxSessionName = 'work';
          final monkeyMux = _MockMonkeyMuxService();
          final service = TmuxService(monkeyMux: monkeyMux);
          addTearDown(() => service.clearCache(882));

          when(
            () => monkeyMux.runClientCommand(
              session,
              'work',
              any(),
              priority: any(named: 'priority'),
            ),
          ).thenAnswer(
            (_) async => const TerminalClientCommandResult(
              output: '/home/dev/.local/bin/claude\n',
              exitCode: 0,
            ),
          );

          final tools = await service.detectInstalledAgentTools(session);

          expect(tools, {AgentLaunchTool.claudeCode});
          verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
          verify(
            () => monkeyMux.runClientCommand(
              session,
              'work',
              any(
                that: allOf(
                  contains('.profile'),
                  contains('.zprofile'),
                  contains('export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8;'),
                ),
              ),
            ),
          ).called(1);
        },
      );

      test('detectInstalledAgentTools caches secondary executables for resolveAgentToolExecutable', () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        final session =
            SshSession(
                connectionId: 883,
                hostId: 3,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'win.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'main';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(883));

        when(
          () => monkeyMux.runClientCommand(
            session,
            'main',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer(
          (_) async => const TerminalClientCommandResult(
            output:
                'C:/tools/opencode2.exe\n'
                'C:/tools/github-copilot.cmd\n'
                'C:/Users/dev/.local/bin/cursor-agent.cmd\n',
            exitCode: 0,
          ),
        );

        final tools = await service.detectInstalledAgentTools(session);
        expect(tools, {
          AgentLaunchTool.openCode,
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.cursorAgent,
        });

        // Both secondary-only tools and shadowed-path Cursor resolve from the
        // detection cache with no extra remote round-trip.
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.openCode,
          ),
          'opencode2',
        );
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.copilotCli,
          ),
          'github-copilot',
        );
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.cursorAgent,
          ),
          r'C:\Users\dev\.local\bin\cursor-agent.cmd',
        );
        verify(
          () => monkeyMux.runClientCommand(
            session,
            'main',
            any(),
            priority: any(named: 'priority'),
          ),
        ).called(1);
      });

      test('resolveAgentToolExecutable warms batched cache once on cold cache and reuses it across tools', () async {
        final client = MockSshClient();
        final session =
            SshSession(
                connectionId: 884,
                hostId: 4,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'unix.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(884));

        when(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer(
          (_) async => const TerminalClientCommandResult(
            output:
                '/usr/local/bin/github-copilot\n'
                '/usr/local/bin/opencode2\n',
            exitCode: 0,
          ),
        );

        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.copilotCli,
          ),
          'github-copilot',
        );
        // Subsequent lookups (other installed tools, missing tools, and
        // detectInstalledAgentTools) reuse the batched cache with zero extra
        // round-trips.
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.openCode,
          ),
          'opencode2',
        );
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.claudeCode,
          ),
          'claude',
        );
        expect(await service.detectInstalledAgentTools(session), {
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.openCode,
        });
        verify(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(that: allOf(contains('github-copilot'), contains('opencode2'))),
            priority: any(named: 'priority'),
          ),
        ).called(1);
      });

      test('resolveAgentToolExecutable joins an in-flight detectInstalledAgentTools probe and skips single-candidate tools', () async {
        final client = MockSshClient();
        final session =
            SshSession(
                connectionId: 885,
                hostId: 5,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'unix.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(885));

        // Tools with a single candidate never trigger a remote probe.
        expect(
          await service.resolveAgentToolExecutable(session, AgentLaunchTool.pi),
          'pi',
        );
        verifyNever(
          () => monkeyMux.runClientCommand(
            session,
            any(),
            any(),
            priority: any(named: 'priority'),
          ),
        );

        final probeCompleter = Completer<TerminalClientCommandResult>();
        when(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) => probeCompleter.future);

        final detectFuture = service.detectInstalledAgentTools(session);
        final copilotFuture = service.resolveAgentToolExecutable(
          session,
          AgentLaunchTool.copilotCli,
        );
        final codexFuture = service.resolveAgentToolExecutable(
          session,
          AgentLaunchTool.codex,
        );
        probeCompleter.complete(
          const TerminalClientCommandResult(
            output:
                '/usr/local/bin/github-copilot\n'
                '/usr/local/bin/codex-cli\n',
            exitCode: 0,
          ),
        );

        expect(await detectFuture, {
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.codex,
        });
        expect(await copilotFuture, 'github-copilot');
        expect(await codexFuture, 'codex-cli');
        verify(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(),
            priority: any(named: 'priority'),
          ),
        ).called(1);
      });

      test('throws instead of caching empty when MonkeyMux probe exits non-zero with no output', () async {
        final client = MockSshClient();
        final session =
            SshSession(
                connectionId: 886,
                hostId: 6,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'dash.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(886));

        when(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer(
          (_) async =>
              const TerminalClientCommandResult(output: '', exitCode: 2),
        );

        await expectLater(
          service.detectInstalledAgentTools(session),
          throwsA(isA<StateError>()),
        );
        expect(TmuxService.hasInstalledAgentToolsCacheEntry(886), isFalse);
        verify(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(
              that: allOf(
                contains('[ -r ~/.profile ] && . ~/.profile'),
                contains('[ -r ~/.bash_profile ] && . ~/.bash_profile'),
                contains('[ -r ~/.zprofile ] && . ~/.zprofile'),
              ),
            ),
            priority: any(named: 'priority'),
          ),
        ).called(1);
      });

      test('refreshInstalledAgentTools preserves cache during probe/failure and notifies listenable on change', () async {
        final client = MockSshClient();
        final session =
            SshSession(
                connectionId: 887,
                hostId: 7,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'unix.example.com',
                  port: 22,
                  username: 'dev',
                ),
              )
              ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
              ..remoteMuxSessionName = 'work';
        final monkeyMux = _MockMonkeyMuxService();
        final service = TmuxService(monkeyMux: monkeyMux);
        addTearDown(() => service.clearCache(887));

        final observed = <Set<AgentLaunchTool>?>[];
        final listenable = service.installedAgentToolsListenable(887)!;
        void listener() => observed.add(listenable.value);
        listenable.addListener(listener);
        addTearDown(() => listenable.removeListener(listener));

        var callCount = 0;
        final refreshCompleter = Completer<TerminalClientCommandResult>();
        when(
          () => monkeyMux.runClientCommand(
            session,
            'work',
            any(),
            priority: any(named: 'priority'),
          ),
        ).thenAnswer((_) {
          callCount++;
          if (callCount == 1) {
            return Future.value(
              const TerminalClientCommandResult(
                output: '/usr/local/bin/github-copilot\n',
                exitCode: 0,
              ),
            );
          }
          if (callCount == 2) {
            return refreshCompleter.future;
          }
          return Future.value(
            const TerminalClientCommandResult(output: '', exitCode: 2),
          );
        });

        expect(await service.detectInstalledAgentTools(session), {
          AgentLaunchTool.copilotCli,
        });
        expect(observed, [
          {AgentLaunchTool.copilotCli},
        ]);

        // Start a non-destructive refresh: existing cache & preferred executable stay intact.
        final refresh1 = service.refreshInstalledAgentTools(session);
        final refresh2 = service.refreshInstalledAgentTools(session);
        expect(
          await service.resolveAgentToolExecutable(
            session,
            AgentLaunchTool.copilotCli,
          ),
          'github-copilot',
        );
        expect(callCount, 2);

        refreshCompleter.complete(
          const TerminalClientCommandResult(
            output:
                '/usr/local/bin/github-copilot\n'
                '/usr/local/bin/pi\n',
            exitCode: 0,
          ),
        );
        expect(await refresh1, {
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.pi,
        });
        expect(await refresh2, {
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.pi,
        });
        expect(observed.last, {AgentLaunchTool.copilotCli, AgentLaunchTool.pi});

        // A failing refresh leaves the previously cached tools intact.
        await expectLater(
          service.refreshInstalledAgentTools(session),
          throwsA(isA<StateError>()),
        );
        expect(await service.detectInstalledAgentTools(session), {
          AgentLaunchTool.copilotCli,
          AgentLaunchTool.pi,
        });
      });
    });
  });
}
