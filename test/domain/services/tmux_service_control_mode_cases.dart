import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/shell_quoting.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

import '../../helpers/mock_ssh_exec_session.dart';

String _tmuxSendKeysHex(String value) => value.codeUnits
    .map((codeUnit) => codeUnit.toRadixString(16).padLeft(2, '0'))
    .join(' ');

Future<ProcessResult?> _tryRunProcess(
  String executable,
  List<String> arguments,
) async {
  try {
    return await Process.run(executable, arguments);
  } on ProcessException {
    return null;
  }
}

/// Registers tests from tmux_service_control_mode_test.dart.
void registerDomainServicesTmuxServiceControlModeTests() {
  group('tmux_service_control_mode', () {
    test('keeps production exec channel backoff schedule', () {
      expect(resolveTmuxExecChannelBackoffDelay(1), const Duration(seconds: 2));
      expect(resolveTmuxExecChannelBackoffDelay(2), const Duration(seconds: 4));
      expect(resolveTmuxExecChannelBackoffDelay(3), const Duration(seconds: 8));
      expect(
        resolveTmuxExecChannelBackoffDelay(4),
        const Duration(seconds: 16),
      );
      expect(
        resolveTmuxExecChannelBackoffDelay(5),
        const Duration(seconds: 30),
      );
    });

    setUpAll(() {
      registerFallbackValue(Uint8List(0));
    });

    group('control mode command builders', () {
      test('attach command starts tmux in control mode without wait-exit', () {
        expect(
          buildTmuxControlModeAttachCommand('dev\'s session'),
          'tmux -CC attach-session -f '
          'ignore-size,no-output '
          r"-t 'dev'\''s session'",
        );
      });

      test(
        'attach command includes reusable tmux client flags when provided',
        () {
          expect(
            buildTmuxControlModeAttachCommand(
              'main',
              extraFlags: '-x 160 -S /tmp/tmux-socket -n editor',
            ),
            "tmux -S '/tmp/tmux-socket' -CC attach-session -f "
            'ignore-size,no-output '
            "-t 'main'",
          );
        },
      );

      test('extracts only reusable client flags from tmux extra flags', () {
        expect(
          resolveTmuxClientFlagsFromExtraFlags(
            r'-x 160 -S "/tmp/tmux socket" -y 48 \; set status off',
          ),
          "-S '/tmp/tmux socket'",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags('-L alerts -f ~/.tmux.conf'),
          r"""-L 'alerts' -f "$HOME"'/.tmux.conf'""",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags('-x 200 -n editor'),
          isNull,
        );
      });

      test('ignores client flags when any part of the input is malformed', () {
        for (final flags in [
          '-S socket ; "unfinished',
          r'-L socket\',
          '-S a\n-L b',
        ]) {
          expect(
            resolveTmuxClientFlagsFromExtraFlags(flags),
            isNull,
            reason: flags,
          );
        }
      });

      test('shell-quotes reusable client flag values', () {
        expect(
          resolveTmuxClientFlagsFromExtraFlags(r'-S "$(touch /tmp/pwn)"'),
          r"-S '$(touch /tmp/pwn)'",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags('-L `id` -f /tmp/>out'),
          "-L '`id`' -f '/tmp/>out'",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags(
            '-S/tmp/sock;id -Lname&&id -f/tmp/sock|id',
          ),
          "-S '/tmp/sock;id' -L 'name&&id' -f '/tmp/sock|id'",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags(
            '-S /tmp/socket ; set status off',
          ),
          "-S '/tmp/socket'",
        );
        expect(
          resolveTmuxClientFlagsFromExtraFlags("""-S "" -L ''"""),
          "-S '' -L ''",
        );
      });

      test(
        'subscription command watches all windows in the attached session',
        () {
          const sep = tmuxWindowFieldSeparator;
          expect(
            buildTmuxWindowSubscriptionCommand('flutty-1-42'),
            'refresh-client -B '
            "'flutty-1-42:@*:"
            '#{window_index}$sep#{window_name}$sep#{window_active}$sep'
            '#{pane_current_command}$sep#{pane_current_path}$sep'
            '#{window_flags}$sep#{pane_title}$sep#{window_activity}$sep'
            '#{pane_start_command}$sep'
            '#{@flutty_agent_tool}$sep'
            '#{window_id}$sep'
            '#{pane_pid}$sep'
            '#{@flutty_agent_session_id}$sep'
            '#{@flutty_agent_session_title}$sep'
            "#{@flutty_agent_session_confidence}'",
          );
        },
      );

      test('refresh command redraws non-control clients for a session', () {
        expect(
          buildTmuxRefreshForegroundClientsCommand("dev's session"),
          r'SEP=$(printf "\037"); '
          'tmux -u list-clients -t '
          r"'dev'\''s session' -F "
          r'"#{client_control_mode}${SEP}#{client_name}" '
          '2>/dev/null | '
          r'while IFS="$SEP" read -r control client; do '
          r'[ "$control" = 0 ] || continue; '
          r'[ -n "$client" ] || continue; '
          r'tmux -u refresh-client -t "$client" 2>/dev/null || true; '
          'done',
        );
      });

      test('refresh command reuses tmux client flags', () {
        expect(
          buildTmuxRefreshForegroundClientsCommand(
            'main',
            extraFlags: '-S /tmp/tmux-socket -x 160 -L alerts',
          ),
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            r'refresh-client -t "$client"',
          ),
        );
      });

      test('every tmux call of a script finds a Homebrew tmux', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 1069);
        const service = TmuxService();
        final commands = <String>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              commands.add(command);
              return _buildOpenExecSession(
                stdout: command.contains('command -v tmux')
                    ? 'zsh\n/opt/homebrew/bin/tmux\n${_doneMarker()}'
                    : _doneMarker(),
              );
            });
        Future<String> themeCommand() async {
          await service.refreshTerminalTheme(
            session,
            'tmux -u work',
            TerminalThemes.dracula,
          );
          return commands.last;
        }

        final beforeLookup = await themeCommand();
        expect(beforeLookup, contains(remoteZshLoginPathPrefix));
        expect(beforeLookup, contains(remoteSystemPathPrefix));

        await service.foregroundSessionNameOrThrow(session);
        final afterLookup = await themeCommand();
        const lookup = "PATH='/opt/homebrew/bin':\"\$PATH\"; ";
        expect(afterLookup, contains(lookup));
        expect(
          afterLookup.indexOf(lookup),
          lessThan(afterLookup.indexOf('tmux -u list-panes')),
        );
        // The session's name is not a call.
        expect(afterLookup, contains("'tmux -u work'"));
      });

      test('parses foreground client names for control refresh', () {
        expect(
          parseForegroundClientNamesForRefresh(
            [
              '1\x1fcontrol-client',
              '0\x1f/dev/ttys001',
              '0\x1fandroid-client',
              '0\x1f',
              '',
            ].join('\n'),
          ),
          ['/dev/ttys001', 'android-client'],
        );
      });

      test('reads the active remote tmux server version', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 1067);
        const service = TmuxService();
        final commands = <String>[];

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.single as String);
              return _buildOpenExecSession(stdout: '3.4\n${_doneMarker()}');
            });

        final version = await service.detectedVersion(
          session,
          'work',
          extraFlags: '-S /tmp/tmux-socket',
        );

        expect(version, '3.4');
        expect(
          commands.single,
          contains(
            "tmux -u -S '/tmp/tmux-socket' display-message -p "
            "-t 'work:' '#{version}'",
          ),
        );
      });

      test(
        'returns null when the active tmux version is unavailable',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 1068);
          const service = TmuxService();

          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
            (_) =>
                Future<SSHSession>.error(SSHChannelOpenError(2, 'open failed')),
          );

          expect(await service.detectedVersion(session, 'work'), isNull);
        },
      );

      test('theme refresh command updates pane palette before redraw', () {
        final command = buildTmuxRefreshTerminalThemeCommand(
          "dev's session",
          TerminalThemes.dracula,
        );

        expect(
          command,
          contains(r"tmux -u list-panes -s -t 'dev'\''s session'"),
        );
        expect(command, contains(r'set-option -p -t "$pane"'));
        expect(
          RegExp(r'tmux -u set-option -p -t "\$pane"').allMatches(command),
          hasLength(1),
        );
        expect(command, contains(r'\; set-option -p -t "$pane"'));
        expect(command, contains("'pane-colours[5]' '#ff79c6'"));
        expect(command, contains("'pane-colours[6]' '#8be9fd'"));
        expect(
          command,
          contains(
            r'#{pane_active}${SEP}#{alternate_on}${SEP}#{pane_current_command}${SEP}#{pane_start_command}',
          ),
        );
        expect(
          command,
          contains(
            r'{ while IFS="$SEP" read -r pane active alternate pane_command pane_start_command',
          ),
        );
        expect(command, isNot(contains(r'if [ "$active" = 1 ]')));
        expect(command, isNot(contains('window_active')));
        // Only agents known to enable focus reporting get the nudge: tmux
        // cannot tell whether a pane opted into DECSET 1004, and send-keys -H
        // would feed escape bytes to `cat > file` or a password prompt.
        expect(command, isNot(contains(r'[ "$alternate" = 1 ]')));
        expect(command, isNot(contains('flutty_is_shell_command_name')));
        expect(command, isNot(contains(r'[ "$theme_refresh_tui" = 1 ]')));
        expect(command, isNot(contains('theme_refresh_tui=0')));
        expect(command, contains('flutty_set_agent_tool_from_command_name'));
        expect(
          command,
          isNot(contains('flutty_set_agent_tool_from_exact_name')),
        );
        expect(command, contains('flutty_is_generic_runtime_command_name'));
        expect(command, contains('flutty_set_agent_tool_from_command_text'));
        expect(command, contains(r'current_agent_tool=$agent_tool'));
        expect(
          command,
          contains(r'flutty_set_agent_tool_from_command_name "$pane_command"'),
        );
        expect(
          command,
          contains(r'flutty_is_generic_runtime_command_name "$pane_command"'),
        );
        expect(
          command,
          contains(
            r'flutty_set_agent_tool_from_command_text "$pane_start_command"',
          ),
        );
        expect(command, contains('claude|claude-*'));
        expect(command, contains('copilot|copilot-*|github-copilot)'));
        expect(command, contains('codex|codex-*'));
        expect(command, contains('opencode|opencode2|opencode-*|open-code)'));
        expect(command, contains('agy|agy-*|antigravity|antigravity-*'));
        expect(command, contains('cursor-agent|cursor-agent-*)'));
        expect(command, contains('pi|pi-*)'));
        expect(command, contains('hermes|hermes-*)'));
        expect(command, contains('openclaw|openclaw-*)'));
        expect(command, contains('grok|grok-*)'));
        expect(command, contains('muse|muse-*)'));
        // Gemini CLI is unsupported: it must not be classified as an agent
        // pane nor receive focus-transition injections.
        expect(command, isNot(contains('gemini')));
        expect(
          command,
          contains('node|nodejs|npm|npx|bun|deno|python|python3'),
        );
        expect(command, isNot(contains(r'case "$pane_title" in')));
        expect(command, isNot(contains('*Copilot*|*copilot*')));
        expect(command, isNot(contains('*Codex*|*codex*')));
        expect(command, isNot(contains('*OpenCode*|*opencode*')));
        expect(command, isNot(contains('foreground_tui=1')));
        expect(command, isNot(contains(r'[ "$active" = 1 ]')));
        expect(command, contains('flutty_theme_refresh_pane'));
        expect(command, contains(') & ;;'));
        expect(command, contains('done; wait; };'));
        expect(command, contains(r'if [ -n "$current_agent_tool" ]; then'));
        expect(command, contains(r'case "$agent_tool" in'));
        expect(command, contains('copilot|codex)'));
        expect(command, contains('claude|opencode|antigravity)'));
        final directBranchStart = command.indexOf(
          r'if [ -n "$current_agent_tool" ]; then',
        );
        expect(directBranchStart, isNonNegative);
        final directBranch = command.substring(directBranchStart);
        expect(directBranch.indexOf(r'case "$agent_tool" in'), greaterThan(0));
        expect(command, contains(r'send-keys -t "$pane" -H'));
        expect(command, contains(r'refresh-client -t "$client" -r "$pane":'));
        expect(
          command,
          contains(r'#{client_control_mode}${SEP}#{client_name}'),
        );
        expect(command, contains(r'while IFS="$SEP" read -r control client'));
        expect(command, contains(r'[ "$control" = 0 ] || continue;'));
        expect(
          command,
          contains(
            buildTerminalThemeModeReport(isDark: TerminalThemes.dracula.isDark),
          ),
        );
        expect(
          command,
          contains(
            buildTerminalThemeOscResponse(
              theme: TerminalThemes.dracula,
              code: '10',
              args: const ['?'],
            ),
          ),
        );
        expect(
          command,
          contains(
            buildTerminalThemeOscResponse(
              theme: TerminalThemes.dracula,
              code: '11',
              args: const ['?'],
            ),
          ),
        );
        expect(command, contains('1b 5b 4f'));
        expect(command, contains('1b 5b 49'));
        final copilotCodexBranchStart = directBranch.indexOf('copilot|codex)');
        final otherAgentBranchStart = directBranch.indexOf(
          'claude|opencode|antigravity)',
        );
        final focusOutHex = _tmuxSendKeysHex('\x1b[O');
        final focusInHex = _tmuxSendKeysHex('\x1b[I');
        final themeModeHexPrefix = _tmuxSendKeysHex('\x1b[?997;');
        final oscHexPrefix = _tmuxSendKeysHex('\x1b]');
        expect(copilotCodexBranchStart, isNonNegative);
        expect(otherAgentBranchStart, greaterThan(copilotCodexBranchStart));
        final copilotCodexBranch = directBranch.substring(
          copilotCodexBranchStart,
          otherAgentBranchStart,
        );
        final otherAgentBranch = directBranch.substring(otherAgentBranchStart);
        expect(copilotCodexBranch, contains(focusInHex));
        expect(copilotCodexBranch, isNot(contains(focusOutHex)));
        expect(copilotCodexBranch, isNot(contains(themeModeHexPrefix)));
        expect(copilotCodexBranch, isNot(contains(oscHexPrefix)));
        expect(otherAgentBranch, contains(focusOutHex));
        expect(otherAgentBranch, contains(focusInHex));
        expect(otherAgentBranch, isNot(contains(themeModeHexPrefix)));
        expect(otherAgentBranch, isNot(contains(oscHexPrefix)));
        expect(command, isNot(contains('sleep 0.25')));
        final tmuxCacheReports = [
          buildTerminalThemeModeReport(isDark: TerminalThemes.dracula.isDark),
          buildTerminalThemeRefreshReports(TerminalThemes.dracula),
        ];
        expect(
          RegExp(r'refresh-client -t "\$client" -r "\$pane":')
              .allMatches(command),
          hasLength(tmuxCacheReports.length),
        );
        for (final report in tmuxCacheReports) {
          expect(command, contains(report));
        }
        expect(
          command,
          contains(
            buildTerminalThemeRefreshReportList(TerminalThemes.dracula).join(),
          ),
        );
        expect(command, contains(r'send-keys -t "$pane" -H 1b 5b 49'));
        expect(command, contains(r'send-keys -t "$pane" -H 1b 5b 4f'));
        expect(
          command,
          isNot(contains(r'send-keys -t "$pane" -H 1b 5b 3f 39 39 37')),
        );
        expect(command, isNot(contains(r'send-keys -t "$pane" -H 1b 5d')));
        expect(
          command,
          contains(
            r'if [ "$(tmux -u show-options -gqv allow-passthrough 2>/dev/null)" = off ]; '
            'then tmux -u set-option -gq allow-passthrough on 2>/dev/null || true; fi;',
          ),
        );
        expect(
          command,
          contains(r"tmux -u list-clients -t 'dev'\''s session'"),
        );
      });

      test('theme refresh command reuses tmux client flags', () {
        final command = buildTmuxRefreshTerminalThemeCommand(
          'main',
          TerminalThemes.githubLightDefault,
          extraFlags: '-S /tmp/tmux-socket -x 160 -L alerts',
        );

        expect(
          command,
          contains(
            r'if [ "$(tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            'show-options -gqv allow-passthrough 2>/dev/null)" = off ]; then '
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            'set-option -gq allow-passthrough on 2>/dev/null || true; fi;',
          ),
        );
        expect(
          command,
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            'list-panes',
          ),
        );
        expect(
          command,
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            r"""set-option -p -t "$pane" 'pane-colours[0]'""",
          ),
        );
        expect(
          command,
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            r'refresh-client -t "$client" -r "$pane":',
          ),
        );
        expect(
          command,
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            r'send-keys -t "$pane" -H',
          ),
        );
        expect(
          command,
          contains(
            'tmux -u -S '
            "'/tmp/tmux-socket' -L 'alerts' "
            r'refresh-client -t "$client"',
          ),
        );
      });

      test('allow-passthrough guards preserve global all and local overrides on live tmux', () async {
        if (Platform.isWindows) {
          return;
        }
        final versionResult = await _tryRunProcess('tmux', const ['-V']);
        if (versionResult == null || versionResult.exitCode != 0) {
          return;
        }
        final versionMatch = RegExp(r'tmux\s+(\d+)\.(\d+)')
            .firstMatch(versionResult.stdout as String);
        if (versionMatch == null) {
          return;
        }
        final major = int.parse(versionMatch.group(1)!);
        final minor = int.parse(versionMatch.group(2)!);
        if (major < 3 || (major == 3 && minor < 4)) {
          return;
        }

        final tempDir = await Directory.systemTemp.createTemp(
          "monkeyssh tmux 'kitty' ",
        );
        final socketPath = "${tempDir.path}/my sock'1.sock";
        final quotedSocket = "'${socketPath.replaceAll("'", "'\"'\"'")}'";

        Future<ProcessResult> runTmux(List<String> args) =>
            Process.run('tmux', ['-S', socketPath, ...args]);

        Future<String> showOption(List<String> args) async {
          final result = await runTmux(['show-options', ...args]);
          expect(result.exitCode, 0, reason: '${result.stderr}');
          return (result.stdout as String).trim();
        }

        Future<ProcessResult> runShell(String command) =>
            Process.run('/bin/sh', ['-c', command]);

        addTearDown(() async {
          await runTmux(const ['kill-server']);
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        });

        // 1. Launch-path fragment: default off -> on on a custom socket with
        //    spaces and a single quote in its path.
        final startResult = await runShell(
          'tmux -S $quotedSocket -f /dev/null new-session -d -s s1 '
          '$tmuxEnableFocusEventsCommand '
          '$tmuxEnableAllowPassthroughCommand',
        );
        expect(startResult.exitCode, 0, reason: '${startResult.stderr}');
        expect(await showOption(const ['-gqv', 'allow-passthrough']), 'on');

        // 2. Launch-path fragment: global `all` + local window/pane `off` must
        //    keep global `all` and leave local overrides `off`.
        await runTmux(const ['set-option', '-gq', 'allow-passthrough', 'all']);
        await runTmux(const [
          'set-option',
          '-w',
          '-t',
          's1:0',
          'allow-passthrough',
          'off',
        ]);
        await runTmux(const [
          'set-option',
          '-p',
          '-t',
          's1:0.0',
          'allow-passthrough',
          'off',
        ]);
        final preserveLaunchResult = await runShell(
          'tmux -S $quotedSocket has-session -t s1 '
          '$tmuxEnableAllowPassthroughCommand',
        );
        expect(
          preserveLaunchResult.exitCode,
          0,
          reason: '${preserveLaunchResult.stderr}',
        );
        expect(await showOption(const ['-gqv', 'allow-passthrough']), 'all');
        expect(
          await showOption(const ['-wqv', '-t', 's1:0', 'allow-passthrough']),
          'off',
        );
        expect(
          await showOption(const ['-pqv', '-t', 's1:0.0', 'allow-passthrough']),
          'off',
        );

        // 3. Launch-path fragment: global `off` + local window/pane `all` must
        //    upgrade global to `on` while preserving the local overrides.
        await runTmux(const ['set-option', '-gq', 'allow-passthrough', 'off']);
        await runTmux(const [
          'set-option',
          '-w',
          '-t',
          's1:0',
          'allow-passthrough',
          'all',
        ]);
        await runTmux(const [
          'set-option',
          '-p',
          '-t',
          's1:0.0',
          'allow-passthrough',
          'all',
        ]);
        final upgradeLaunchResult = await runShell(
          'tmux -S $quotedSocket has-session -t s1 '
          '$tmuxEnableAllowPassthroughCommand',
        );
        expect(
          upgradeLaunchResult.exitCode,
          0,
          reason: '${upgradeLaunchResult.stderr}',
        );
        expect(await showOption(const ['-gqv', 'allow-passthrough']), 'on');
        expect(
          await showOption(const ['-wqv', '-t', 's1:0', 'allow-passthrough']),
          'all',
        );
        expect(
          await showOption(const ['-pqv', '-t', 's1:0.0', 'allow-passthrough']),
          'all',
        );

        // 4. Refresh-path command: global `all` + local `off` preserves both.
        final refreshCommand = buildTmuxRefreshTerminalThemeCommand(
          's1',
          TerminalThemes.dracula,
          extraFlags: '-S $quotedSocket',
        );
        await runTmux(const ['set-option', '-gq', 'allow-passthrough', 'all']);
        await runTmux(const [
          'set-option',
          '-w',
          '-t',
          's1:0',
          'allow-passthrough',
          'off',
        ]);
        await runTmux(const [
          'set-option',
          '-p',
          '-t',
          's1:0.0',
          'allow-passthrough',
          'off',
        ]);
        final preserveRefreshResult = await runShell(refreshCommand);
        expect(
          preserveRefreshResult.exitCode,
          0,
          reason: '${preserveRefreshResult.stderr}',
        );
        expect(await showOption(const ['-gqv', 'allow-passthrough']), 'all');
        expect(
          await showOption(const ['-wqv', '-t', 's1:0', 'allow-passthrough']),
          'off',
        );
        expect(
          await showOption(const ['-pqv', '-t', 's1:0.0', 'allow-passthrough']),
          'off',
        );

        // 5. Refresh-path command: global `off` + local `all` upgrades global
        //    to `on` and preserves local overrides.
        await runTmux(const ['set-option', '-gq', 'allow-passthrough', 'off']);
        await runTmux(const [
          'set-option',
          '-w',
          '-t',
          's1:0',
          'allow-passthrough',
          'on',
        ]);
        await runTmux(const [
          'set-option',
          '-p',
          '-t',
          's1:0.0',
          'allow-passthrough',
          'all',
        ]);
        final upgradeRefreshResult = await runShell(refreshCommand);
        expect(
          upgradeRefreshResult.exitCode,
          0,
          reason: '${upgradeRefreshResult.stderr}',
        );
        expect(await showOption(const ['-gqv', 'allow-passthrough']), 'on');
        expect(
          await showOption(const ['-wqv', '-t', 's1:0', 'allow-passthrough']),
          'on',
        );
        expect(
          await showOption(const ['-pqv', '-t', 's1:0.0', 'allow-passthrough']),
          'all',
        );

        // 6. Flag-type option (matching tmux 3.3's OPTIONS_TABLE_FLAG
        //    allow-passthrough, where `#{option}` formats as `0` while
        //    `show-options -gqv` prints `off`) upgrades `off` -> `on`.
        await runTmux(const ['set-option', '-gq', 'focus-events', 'off']);
        final flagGuard = tmuxEnableAllowPassthroughCommand.replaceAll(
          'allow-passthrough',
          'focus-events',
        );
        final flagResult = await runShell(
          'tmux -S $quotedSocket has-session -t s1 $flagGuard',
        );
        expect(flagResult.exitCode, 0, reason: '${flagResult.stderr}');
        expect(await showOption(const ['-gqv', 'focus-events']), 'on');

        // 7. Unknown option (simulating tmux < 3.3) stays a quiet no-op.
        final unknownGuard = tmuxEnableAllowPassthroughCommand.replaceAll(
          'allow-passthrough',
          'nonexistent-monkeyssh-option',
        );
        final unknownResult = await runShell(
          'tmux -S $quotedSocket has-session -t s1 $unknownGuard',
        );
        expect(unknownResult.exitCode, 0, reason: '${unknownResult.stderr}');
        expect(unknownResult.stderr, isEmpty);
      });

      test('detectInstalledAgentTools caches empty results', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 20);
        const service = TmuxService();
        final execSession = _buildOpenExecSession(stdout: _doneMarker());

        _stubExec(client, (_) async => execSession);

        final first = await service.detectInstalledAgentTools(session);
        final second = await service.detectInstalledAgentTools(session);

        expect(first, isEmpty);
        expect(second, isEmpty);
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
      });

      test('invalidation forces a fresh installed-agent probe', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 22);
        const service = TmuxService();
        var call = 0;
        _stubExec(client, (_) async {
          call += 1;
          return _buildOpenExecSession(
            stdout: call == 1
                ? '/opt/homebrew/bin/claude\n${_doneMarker()}'
                : '/opt/homebrew/bin/opencode\n${_doneMarker()}',
          );
        });

        final before = await service.detectInstalledAgentTools(session);
        service.invalidateInstalledAgentTools(session.connectionId);
        final after = await service.detectInstalledAgentTools(session);

        expect(before, {AgentLaunchTool.claudeCode});
        expect(after, {AgentLaunchTool.openCode});
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
        service.invalidateInstalledAgentTools(session.connectionId);
      });

      for (final clearConnection in [false, true]) {
        test(
          'late tool probe cannot refill cache after clear=$clearConnection',
          () async {
            final client = _MockSshClient();
            final session = _buildSession(client, connectionId: 23);
            const service = TmuxService();
            final pending = Completer<SSHSession>();
            var opens = 0;
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer(
                  (_) => opens++ == 0
                      ? pending.future
                      : Future.value(
                          _buildOpenExecSession(
                            stdout: '/bin/opencode\n${_doneMarker()}',
                          ),
                        ),
                );
            addTearDown(() => service.clearCache(23));
            final old = service.detectInstalledAgentTools(session);
            final oldResult = expectLater(
              old,
              clearConnection
                  ? throwsA(isA<TmuxCommandException>())
                  : completion({AgentLaunchTool.claudeCode}),
            );
            await untilCalled(
              () => client.execute(any(), pty: any(named: 'pty')),
            );
            if (clearConnection) {
              await service.clearCache(23);
            } else {
              service.invalidateInstalledAgentTools(23);
            }
            expect(await service.detectInstalledAgentTools(session), {
              AgentLaunchTool.openCode,
            });
            final lateSession = _buildOpenExecSession(
              stdout: '/bin/claude\n${_doneMarker()}',
            );
            pending.complete(lateSession);
            await oldResult;
            verify(lateSession.close).called(1);
            expect(await service.detectInstalledAgentTools(session), {
              AgentLaunchTool.openCode,
            });
            expect(opens, 2);
          },
        );
      }

      test('prefetchInstalledAgentTools warms the detection cache', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 21);
        const service = TmuxService();
        final execSession = _buildOpenExecSession(
          stdout: '/opt/homebrew/bin/codex\n${_doneMarker()}',
        );

        _stubExec(client, (_) async => execSession);

        await service.prefetchInstalledAgentTools(session);
        final tools = await service.detectInstalledAgentTools(session);

        expect(tools, {AgentLaunchTool.codex});
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
      });

      test(
        'detectInstalledAgentTools uses PowerShell on Windows remotes',
        () async {
          final client = _MockSshClient();
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
          final session = _buildSession(client, connectionId: 66);
          const service = TmuxService();
          final execSession = _buildClosedExecSession(
            stdout: 'C:/Users/demo/AppData/Roaming/npm/copilot.cmd\n',
          );

          _stubExec(client, (_) async => execSession);

          final tools = await service.detectInstalledAgentTools(session);

          expect(tools, {AgentLaunchTool.copilotCli});
          verify(
            () => client.execute(
              any(
                that: allOf(
                  startsWith('powershell -NoProfile -NonInteractive '),
                  isNot(contains('command -v')),
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verify(execSession.close).called(1);
        },
      );

      test(
        'detectInstalledAgentTools caches empty Windows output after timeout',
        () async {
          final client = _MockSshClient();
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
          final session = _buildSession(client, connectionId: 67);
          const service = TmuxService(
            execOutputTimeout: Duration(milliseconds: 1),
          );
          final execSession = _buildOpenExecSession();

          _stubExec(client, (_) async => execSession);

          final first = await service.detectInstalledAgentTools(session);
          final second = await service.detectInstalledAgentTools(session);

          expect(first, isEmpty);
          expect(second, isEmpty);
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
          verify(execSession.close).called(1);
        },
      );

      test(
        'a Windows refresh that times out keeps the agents found before',
        () async {
          final client = _MockSshClient();
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
          final session = _buildSession(client, connectionId: 69);
          const service = TmuxService(
            execOutputTimeout: Duration(milliseconds: 1),
          );
          _queueExec(client, [
            _buildClosedExecSession(
              stdout: 'C:/Users/demo/AppData/Roaming/npm/copilot.cmd\n',
            ),
            _buildOpenExecSession(),
          ]);

          const found = {AgentLaunchTool.copilotCli};
          expect(await service.detectInstalledAgentTools(session), found);
          expect(await service.refreshInstalledAgentTools(session), found);
          expect(await service.detectInstalledAgentTools(session), found);
          expect(service.installedAgentToolsListenable(69)!.value, found);
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
        },
      );

      test('detectInstalledAgentTools destroys hung Windows exec channel on timeout', () async {
        final client = _MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        final session = _buildSession(client, connectionId: 68);
        const service = TmuxService(
          execOutputTimeout: Duration(milliseconds: 1),
        );
        final execSession = MockSessionWithChannel();
        when(() => execSession.stdout).thenAnswer((_) => _openUtf8Stream(''));
        when(() => execSession.stderr).thenAnswer((_) => _openUtf8Stream(''));
        when(() => execSession.done)
            .thenAnswer((_) => Completer<void>().future);
        when(execSession.close).thenAnswer(_ignoreInvocation);
        when(execSession.channel.destroy).thenAnswer(_ignoreInvocation);

        _stubExec(client, (_) async => execSession);

        final result = await service.detectInstalledAgentTools(session);
        await pumpEventQueue();

        expect(result, isEmpty);
        verify(execSession.channel.destroy).called(1);
        verifyNever(execSession.close);
      });

      test('foregroundSessionNameOrThrow ignores unrelated tmux clients', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 22);
        const service = TmuxService();
        _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: _doneMarker()),
          _buildOpenExecSession(stdout: _doneMarker()),
        ]);

        final sessionName = await service.foregroundSessionNameOrThrow(session);

        expect(sessionName, isNull);
        final foregroundCommand =
            verify(
                  () => client.execute(
                    captureAny(that: contains('list-clients')),
                    pty: any(named: 'pty'),
                  ),
                ).captured.single
                as String;
        expect(foregroundCommand, contains('#{client_pid}'));
        expect(foregroundCommand, contains('#{client_control_mode}'));
        expect(foregroundCommand, contains('connection_pid='));
        expect(foregroundCommand, isNot(contains('exit 0')));
        expect(foregroundCommand, contains('break 2'));
        expect(foregroundCommand, isNot(contains('#{client_tty}')));
        // BusyBox `ps` has no `-p`, so the ancestry walk must have an exact
        // `/proc` PPID source or MonkeySSH's own tmux client stops being found.
        expect(foregroundCommand, contains(r'/proc/$1/status'));
        expect(foregroundCommand, contains('PPid:'));
        expect(
          foregroundCommand,
          isNot(contains(r'ps -p "$$"')),
          reason: 'the connection PID must go through the portable ppid_of()',
        );
        // The probe runs on remote POSIX shells, so it must at least parse.
        final syntaxCheck = Process.runSync('sh', [
          '-n',
          '-c',
          foregroundCommand,
        ]);
        expect(
          syntaxCheck.exitCode,
          0,
          reason:
              'generated probe is not valid POSIX shell: ${syntaxCheck.stderr}',
        );
        verifyNever(
          () => client.execute(
            any(that: contains('list-sessions')),
            pty: any(named: 'pty'),
          ),
        );
      });

      test('foregroundSessionNameOrThrow never falls back to another connection', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 23);
        const service = TmuxService();
        _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: _doneMarker()),
        ]);

        final sessionName = await service.foregroundSessionNameOrThrow(session);

        expect(sessionName, isNull);
        verify(
          () => client.execute(
            any(that: contains('list-clients')),
            pty: any(named: 'pty'),
          ),
        ).called(1);
        // `tmux display-message` resolves the host's most recently used
        // session, which may belong to a different SSH login, so it must never
        // be consulted for foreground ownership.
        verifyNever(
          () => client.execute(
            any(that: contains('display-message')),
            pty: any(named: 'pty'),
          ),
        );
      });

      test('currentSessionName returns the foreground tmux client', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 24);
        const service = TmuxService();
        final execSessions = _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: 'work\n${_doneMarker()}'),
        ]);

        final sessionName = await service.currentSessionName(session);

        expect(sessionName, 'work');
        expect(execSessions, isEmpty);
        verify(
          () => client.execute(
            any(that: contains('list-clients')),
            pty: any(named: 'pty'),
          ),
        ).called(1);
        verifyNever(
          () => client.execute(
            any(that: contains('display-message')),
            pty: any(named: 'pty'),
          ),
        );
      });

      test('listWindows serves the last cached snapshot when channels are exhausted', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 32);
        const service = TmuxService();
        const sep = tmuxWindowFieldSeparator;
        var executeCalls = 0;
        final windowLine = [
          '0',
          'shell',
          '1',
          'bash',
          '/tmp/project',
          '*',
          'title',
          '100',
          'bash',
          '',
          '@4',
        ].join(sep);
        final execSession = _buildOpenExecSession(
          stdout: '$windowLine\n${_doneMarker()}',
        );

        _stubExec(client, (_) async {
          executeCalls += 1;
          if (executeCalls == 1) {
            return execSession;
          }
          return Future<SSHSession>.error(
            SSHChannelOpenError(2, 'open failed'),
          );
        });

        final initial = await service.listWindows(session, 'main');
        final cached = await service.listWindows(session, 'main');

        expect(initial, hasLength(1));
        expect(cached, initial);
        expect(cached.single.name, 'shell');
        expect(cached.single.id, '@4');
        // Continue cannot use the same cached active flag as evidence.
        await expectLater(
          service.freshWindows(session, 'main'),
          throwsA(anything),
        );
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
      });

      test(
        'tmux exec opens are deferred while channel backoff is active',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 35);
          const service = TmuxService();
          var executeCalls = 0;

          _stubExec(client, (_) async {
            executeCalls += 1;
            return Future<SSHSession>.error(
              SSHChannelOpenError(2, 'open failed'),
            );
          });

          await expectLater(
            service.listWindows(session, 'main'),
            throwsA(isA<SSHChannelOpenError>()),
          );
          await Future<void>.delayed(Duration.zero);

          await expectLater(
            service.listWindows(session, 'main'),
            throwsA(
              predicate<Object>(
                (error) => error is! SSHChannelOpenError,
                'does not open another SSH channel',
              ),
            ),
          );

          expect(executeCalls, 1);
          expect(TmuxService.hasExecChannelBackoffEntry(35), true);
          expect(TmuxService.execChannelBackoffFailureCountForTesting(35), 1);
        },
      );

      test('currentPanePath reuses cached active window snapshots', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 37);
        const service = TmuxService();
        var executeCalls = 0;

        _stubExec(client, (_) async {
          executeCalls += 1;
          return _buildOpenExecSession(
            stdout:
                '${_tmuxWindowLine(id: '@77', panePid: 77)}\n${_doneMarker()}',
          );
        });

        await service.listWindows(session, 'main');

        final path = await service.currentPanePath(session, 'main');
        final context = await service.currentPaneContext(session, 'main');

        expect(path, '/tmp/project');
        expect(context?.currentPath, '/tmp/project');
        expect(context?.currentCommand, 'copilot');
        expect(executeCalls, 1);
      });

      test('listWindows debounces Copilot metadata refresh bursts', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 34);
        const service = TmuxService(
          agentSessionMetadataRefreshDebounce: Duration(milliseconds: 30),
        );
        final commands = <String>[];
        final windowLines = Queue<String>.of([
          _tmuxWindowLine(id: '@42', panePid: 42, title: 'First'),
          _tmuxWindowLine(id: '@88', panePid: 88, title: 'Second'),
        ]);

        _stubExec(client, (command) async {
          commands.add(command);
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout: '${windowLines.removeFirst()}\n${_doneMarker()}',
            );
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        await service.listWindows(session, 'main');
        await service.listWindows(session, 'main');

        expect(
          commands.where(_isCopilotMetadataCommand),
          isEmpty,
          reason: 'metadata refresh should wait for the debounce window',
        );

        await Future<void>.delayed(const Duration(milliseconds: 80));

        final metadataCommands = commands
            .where(_isCopilotMetadataCommand)
            .toList(growable: false);
        expect(metadataCommands, hasLength(1));
        expect(metadataCommands.single, contains("pane_pids='42 88'"));
      });

      test('identical reloads do not re-run the metadata probe', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 39);
        var now = DateTime.utc(2026);
        final service = TmuxService(
          now: () => now,
          agentSessionMetadataRefreshDebounce: const Duration(milliseconds: 5),
        );
        addTearDown(() => service.clearCache(session.connectionId));
        final commands = <String>[];
        _stubExec(client, (command) async {
          commands.add(command);
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout:
                  '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
            );
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        final first = await service.listWindows(session, 'main');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(commands.where(_isCopilotMetadataCommand), hasLength(1));

        // Past the freshness TTL, a reload with the same agent panes still
        // reuses the cached list instance and leaves the probe to the timer.
        now = now.add(const Duration(seconds: 6));
        final second = await service.listWindows(session, 'main');
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(identical(first, second), isTrue);
        expect(commands.where(_isCopilotMetadataCommand), hasLength(1));
      });

      test('metadata probe skips panes the script cannot identify', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 40);
        const service = TmuxService(
          agentSessionMetadataRefreshDebounce: Duration(milliseconds: 5),
        );
        addTearDown(() => service.clearCache(session.connectionId));
        final commands = <String>[];
        final piWindow = [
          '1',
          'pi',
          '0',
          'pi',
          '/tmp/project',
          '-',
          'Pi',
          '100',
          'pi',
          '',
          '@7',
          '7',
        ].join(tmuxWindowFieldSeparator);
        _stubExec(client, (command) async {
          commands.add(command);
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout:
                  '${_tmuxWindowLine(id: '@42', panePid: 42)}\n'
                  '$piWindow\n${_doneMarker()}',
            );
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        await service.listWindows(session, 'main');
        await Future<void>.delayed(const Duration(milliseconds: 30));

        final probe = commands.where(_isCopilotMetadataCommand).single;
        expect(probe, contains("pane_pids='42'"));
        expect(probe, contains('(claude|claude-code)'));
        expect(probe, contains('(agy|antigravity|antigravity-cli)'));
        expect(probe, contains('tool = "antigravity"'));
      });

      test('agent session metadata refreshes periodically for watches', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 38);
        const service = TmuxService(
          agentSessionMetadataRefreshDebounce: Duration(milliseconds: 5),
          agentSessionMetadataPeriodicRefreshInterval: Duration(
            milliseconds: 40,
          ),
        );
        final commands = <String>[];

        _stubExec(client, (command) async {
          commands.add(command);
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout:
                  '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
            );
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        service.watchWindowChanges(session, 'main');
        await service.listWindows(session, 'main');
        await Future<void>.delayed(const Duration(milliseconds: 25));

        expect(commands.where(_isCopilotMetadataCommand), hasLength(1));

        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(
          commands.where(_isCopilotMetadataCommand).length,
          greaterThanOrEqualTo(2),
        );
      });

      test('agents that went silent are not probed until they print', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 39);
        var now = DateTime.utc(2026);
        final service = TmuxService(
          now: () => now,
          agentSessionMetadataRefreshDebounce: const Duration(milliseconds: 1),
          agentSessionMetadataPeriodicRefreshInterval: const Duration(
            milliseconds: 20,
          ),
        );
        addTearDown(() => service.clearCache(session.connectionId));
        String windowLine(int activity) =>
            _tmuxWindowLine(id: '@42', panePid: 42, activity: activity);
        final control = StreamController<Uint8List>();
        addTearDown(control.close);
        String? subscription;
        final controlSession = _buildInteractiveExecSession(
          stdoutController: control,
          onWrite: (value) =>
              subscription ??= RegExp(r"flutty-[^:'\s]+")
                  .firstMatch(value)
                  ?.group(0),
        );
        var probes = 0;
        _stubExec(client, (command) async {
          if (_isCopilotMetadataCommand(command)) probes++;
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout: '${windowLine(1000)}\n${_doneMarker()}',
            );
          }
          return command.contains('attach-session')
              ? controlSession
              : _buildOpenExecSession(stdout: _doneMarker());
        });
        await service.listWindows(session, 'main');
        final changes = service
            .watchWindowChanges(session, 'main')
            .listen((_) {});
        addTearDown(changes.cancel);
        await _waitUntil(() => subscription != null && probes >= 3);

        now = now.add(const Duration(minutes: 3));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        final whenSilent = probes;
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(probes, whenSilent);

        control.add(
          _utf8Bytes(
            '%subscription-changed $subscription \$1 @42 0 %42 : '
            '${windowLine(1001)}\n',
          ),
        );
        await _waitUntil(() => probes > whenSilent);
      });

      test('Copilot metadata refreshes wait for exec channel backoff', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 35);
        var now = DateTime.utc(2026);
        final service = TmuxService(
          now: () => now,
          execChannelBackoff: (_) => const Duration(milliseconds: 1),
          agentSessionMetadataRefreshDebounce: const Duration(milliseconds: 10),
        );
        addTearDown(() => service.clearCache(session.connectionId));
        var metadataAttempts = 0;

        _stubExec(client, (command) async {
          if (command.contains('list-windows')) {
            return _buildOpenExecSession(
              stdout:
                  '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
            );
          }
          if (_isCopilotMetadataCommand(command)) {
            metadataAttempts += 1;
            if (metadataAttempts == 1) {
              return Future<SSHSession>.error(
                SSHChannelOpenError(2, 'open failed'),
              );
            }
            return _buildOpenExecSession(stdout: _doneMarker());
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        await service.listWindows(session, 'main');
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(metadataAttempts, 1);
        expect(
          TmuxService.hasExecChannelBackoffEntry(session.connectionId),
          true,
        );

        await service.listWindows(session, 'main');
        // Keep the cooldown clock fixed while real timers exercise deferred
        // refreshes, so no retry can race the assertions below.
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(
          metadataAttempts,
          1,
          reason: 'metadata refreshes should not hammer SSH during backoff',
        );

        now = now.add(const Duration(milliseconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 80));

        expect(metadataAttempts, 2);
        expect(
          TmuxService.hasExecChannelBackoffEntry(session.connectionId),
          false,
        );
      });
    });

    group('parseTmuxWindowChangeEventFromControlLine', () {
      const subscriptionName = 'flutty-1-42';
      const sep = tmuxWindowFieldSeparator;

      test('returns a window snapshot event for matching subscriptions', () {
        final snapshotValue = [
          '1',
          'renamed',
          '1',
          'sleep',
          '/tmp',
          '*',
          'custom-title',
          '1712930000',
          'sleep 30',
          'copilot',
          '@12',
          '4321',
          'copilot-session',
          'Copilot live title',
          'medium',
        ].join(sep);
        final event = parseTmuxWindowChangeEventFromControlLine(
          '${r'%subscription-changed flutty-1-42 $1 @1 1 %1 : '}$snapshotValue',
          subscriptionName: subscriptionName,
        );

        expect(event, isA<TmuxWindowSnapshotEvent>());
        final snapshot = event! as TmuxWindowSnapshotEvent;
        expect(snapshot.window.index, 1);
        expect(snapshot.window.name, 'renamed');
        expect(snapshot.window.isActive, isTrue);
        expect(snapshot.window.paneTitle, 'custom-title');
        expect(snapshot.window.paneStartCommand, 'sleep 30');
        expect(snapshot.window.agentTool, AgentLaunchTool.copilotCli);
        expect(snapshot.window.id, '@12');
        expect(snapshot.window.panePid, 4321);
        expect(snapshot.window.activeAgentSessionId, 'copilot-session');
        expect(snapshot.window.agentSessionTitle, 'Copilot live title');
        expect(
          snapshot.window.activeAgentSessionConfidence,
          AgentSessionConfidence.medium,
        );
      });

      test('normalizes the wrapped first control-mode line', () {
        final snapshotValue = [
          '0',
          'shell',
          '1',
          'sleep',
          '/tmp',
          '*',
          'wrapped-title',
          '1712930000',
          'sleep 30',
          '',
          '@3',
        ].join(sep);
        final event = parseTmuxWindowChangeEventFromControlLine(
          '\u001bP1000p'
          '${r'%subscription-changed flutty-1-42 $1 @1 1 %1 : '}'
          '$snapshotValue',
          subscriptionName: subscriptionName,
        );

        expect(event, isA<TmuxWindowSnapshotEvent>());
        final snapshot = event! as TmuxWindowSnapshotEvent;
        expect(snapshot.window.displayTitle, 'wrapped-title');
        expect(snapshot.window.id, '@3');
      });

      test(
        'returns reload events for lifecycle notifications without snapshots',
        () {
          for (final line in [
            '%window-add @1',
            '%window-close @1',
            '%unlinked-window-add @1',
            '%unlinked-window-close @1',
            '%pane-mode-changed %1',
          ]) {
            expect(
              parseTmuxWindowChangeEventFromControlLine(
                line,
                subscriptionName: subscriptionName,
              ),
              isA<TmuxWindowReloadEvent>(),
            );
          }
        },
      );

      test(
        'ignores noise and notifications that should rely on snapshots instead',
        () {
          for (final line in [
            r'%subscription-changed other-subscription $1 @1 1 %1 : updated',
            '%window-renamed @1 🔥 test-emoji',
            r'%session-window-changed $1 @1',
            '%begin 1 2 0',
            '%output %1 hello',
            '',
          ]) {
            expect(
              parseTmuxWindowChangeEventFromControlLine(
                line,
                subscriptionName: subscriptionName,
              ),
              isNull,
            );
          }
        },
      );
    });

    group('diagnosticTmuxControlLineKind', () {
      test('returns only the control marker category', () {
        for (final (line, kind) in [
          (
            r'%subscription-changed flutty-1-42 $1 @1 1 %1 : private details',
            'subscription_changed',
          ),
          ('%window-renamed @1 private-name', 'window_renamed'),
          ('', 'empty'),
          ('unrecognized payload', 'other'),
        ]) {
          expect(diagnosticTmuxControlLineKind(line), kind);
          expect(diagnosticTmuxControlLineKind('\x1bP1000p$line\x1b\\'), kind);
        }
      });
    });

    group('shouldScheduleTmuxWindowReloadFallback', () {
      const subscriptionName = 'flutty-1-42';

      test(
        'schedules fallback reloads for window signals that may miss snapshots',
        () {
          for (final line in [
            r'%subscription-changed flutty-1-42 $1 @1 1 %1 : malformed',
            r'%session-window-changed $1 @1',
            '%window-add @1',
            '%window-renamed @1 renamed-window',
          ]) {
            expect(
              shouldScheduleTmuxWindowReloadFallback(
                line,
                subscriptionName: subscriptionName,
              ),
              isTrue,
            );
          }
        },
      );

      test('ignores unrelated control-mode noise', () {
        for (final line in [
          r'%subscription-changed other-subscription $1 @1 1 %1 : value',
          '%output %1 hello',
        ]) {
          expect(
            shouldScheduleTmuxWindowReloadFallback(
              line,
              subscriptionName: subscriptionName,
            ),
            isFalse,
          );
        }
      });

      test('preserves add and close reloads through later snapshots', () {
        for (final (line, preserved) in [
          ('%window-add @1', true),
          ('%unlinked-window-close @1', true),
          (r'%session-window-changed $1 @1', false),
        ]) {
          expect(
            shouldPreserveTmuxWindowReloadThroughSnapshots(line),
            preserved,
          );
          expect(
            shouldPreserveTmuxWindowReloadThroughSnapshots(
              '\x1bP1000p$line\x1b\\',
            ),
            preserved,
          );
        }
      });
    });

    group('tmux window action helpers', () {
      test('parses the current pane path from display-message output', () {
        expect(
          parseTmuxCurrentPaneContext('/tmp/project\n')?.currentPath,
          '/tmp/project',
        );
        expect(
          parseTmuxCurrentPaneContext('\n  /tmp/workspace  \n')?.currentPath,
          '/tmp/workspace',
        );
        final context = parseTmuxCurrentPaneContext('/tmp/project\x1fzsh\n');
        expect(context?.currentPath, '/tmp/project');
        expect(context?.currentCommand, 'zsh');
        expect(parseTmuxCurrentPaneContext(' \n \n')?.currentPath, isNull);
      });

      test('hasForegroundClientOrThrow requires the primary terminal session to match', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 24);
        const service = TmuxService();
        final execSessions = _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: 'other\n${_doneMarker()}'),
        ]);

        final hasForegroundClient = await service.hasForegroundClientOrThrow(
          session,
          'work',
        );

        expect(hasForegroundClient, isFalse);
        expect(execSessions, isEmpty);
        final foregroundCommand =
            verify(
                  () => client.execute(
                    captureAny(that: contains('list-clients')),
                    pty: any(named: 'pty'),
                  ),
                ).captured.single
                as String;
        expect(foregroundCommand, contains('#{client_pid}'));
        expect(foregroundCommand, contains('#{client_control_mode}'));
      });
    });

    group('tmux exec recovery', () {
      test('listWindows propagates exec channel open timeouts', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 36);
        const service = TmuxService(execOpenTimeout: Duration(milliseconds: 1));

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => Completer<SSHSession>().future);

        await expectLater(
          service.listWindows(session, 'main'),
          throwsA(isA<TimeoutException>()),
        );
      });

      test(
        'listWindows completes when stdout stays open after the done marker',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final execSession = _buildOpenExecSession(
            stdout:
                '1\x1feditor\x1f1\x1fvim\x1f/tmp\x1f*\x1fvim-title\x1f1712930000\n'
                '${_doneMarker()}',
          );

          _stubExec(client, (_) async => execSession);

          final windows = await service.listWindows(session, 'main');

          expect(windows, hasLength(1));
          expect(windows.single.index, 1);
          expect(windows.single.name, 'editor');
          verify(execSession.close).called(1);
        },
      );

      test(
        'listWindows uses only reusable client flags when provided',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final execSession = _buildOpenExecSession(
            stdout:
                '1\x1feditor\x1f1\x1fvim\x1f/tmp\x1f*\x1fvim-title\x1f1712930000\n'
                '${_doneMarker()}',
          );

          _stubExec(client, (_) async => execSession);

          await service.listWindows(
            session,
            'main',
            extraFlags: r'-S /tmp/socket -x 160 \; set status off',
          );

          final command =
              verify(() => client.execute(captureAny(), pty: any(named: 'pty')))
                      .captured
                      .single
                  as String;
          expect(
            command,
            contains("tmux -u -S '/tmp/socket' list-windows -t 'main' -F "),
          );
          expect(command, isNot(contains('set status off')));
        },
      );

      test('listWindows coalesces duplicate in-flight reloads', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService();
        final openCompleter = Completer<SSHSession>();
        final execSession = _buildOpenExecSession(
          stdout:
              '1\x1feditor\x1f1\x1fvim\x1f/tmp\x1f*\x1fvim-title\x1f1712930000\n'
              '${_doneMarker()}',
        );

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => openCompleter.future);

        final first = service.listWindows(session, 'main');
        final second = service.listWindows(session, 'main');
        openCompleter.complete(execSession);

        final results = await Future.wait([first, second]);

        expect(results[0], hasLength(1));
        expect(results[1], orderedEquals(results[0]));
        expect(
          () => results[0].add(
            const TmuxWindow(index: 2, name: 'other', isActive: false),
          ),
          throwsUnsupportedError,
        );
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
        verify(execSession.close).called(1);
      });

      test('listWindows reads split markers and fragmented large output', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService();
        final title = 'x' * 100000;
        final exec = _buildOpenExecSession();
        final bytes = utf8.encode(
          '1\x1feditor\x1f1\x1fvim\x1f/tmp\x1f*\x1f$title\x1f1712930000\n${_doneMarker()}',
        );
        when(() => exec.stdout).thenAnswer(
          (_) => Stream<Uint8List>.multi((controller) {
            for (var offset = 0; offset < bytes.length; offset += 7) {
              controller.add(
                Uint8List.fromList(
                  bytes.sublist(offset, (offset + 7).clamp(0, bytes.length)),
                ),
              );
            }
          }),
        );
        _stubExec(client, (_) async => exec);
        final windows = await service.listWindows(session, 'main');
        expect(windows.single.paneTitle, title);
        verify(exec.close).called(1);
      });

      test('listWindows ignores done-marker text inside tmux fields', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService();
        final execSession = _buildOpenExecSession(
          stdout:
              '1\x1f$_execDoneMarker\x1f1\x1fvim\x1f/tmp\x1f*\x1ftitle $_execDoneMarker:1\x1f1712930000\n'
              '${_doneMarker()}',
        );

        _stubExec(client, (_) async => execSession);

        final windows = await service.listWindows(session, 'main');

        expect(windows, hasLength(1));
        expect(windows.single.name, _execDoneMarker);
        expect(windows.single.paneTitle, 'title $_execDoneMarker:1');
        verify(execSession.close).called(1);
      });

      test(
        'createWindow tags agent windows and targets the created index',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final commandSession = _buildOpenExecSession(stdout: _doneMarker());
          _queueExec(client, [
            _buildOpenExecSession(stdout: '4\n${_doneMarker()}'),
            _buildOpenExecSession(stdout: _doneMarker()),
            commandSession,
          ]);

          await service.createWindow(
            session,
            'main',
            command: 'copilot --resume copilot-session --allow-all-tools',
            name: 'copilot',
            workingDirectory: '/tmp/project',
          );
          await untilCalled(commandSession.close);

          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u new-window -P -F '#{window_index}' -t "
                  "'main' -c '/tmp/project' -n 'copilot'",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u set-option -w -t 'main:4' "
                  r"@flutty_agent_tool 'copilot' \; "
                  "set-option -w -t 'main:4' "
                  r"@flutty_agent_session_id 'copilot-session' \; "
                  "set-option -w -t 'main:4' "
                  r"@flutty_agent_session_confidence 'high' \; "
                  "set-option -w -t 'main:4' @flutty_agent_session_updated_at",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u send-keys -t 'main:4' "
                  "'copilot --resume copilot-session --allow-all-tools' Enter",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
        },
      );

      test('createWindow rewrites default agent executables from warm cache consistently without extra probes', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 175);
        const service = TmuxService();
        addTearDown(() => service.clearCache(175));
        final copilotSendKeys = _buildOpenExecSession(stdout: _doneMarker());
        final openCodeSendKeys = _buildOpenExecSession(stdout: _doneMarker());
        _queueExec(client, [
          // Single batched detectInstalledAgentTools probe.
          _buildOpenExecSession(
            stdout:
                '/usr/local/bin/github-copilot\n'
                '/usr/local/bin/opencode2\n'
                '${_doneMarker()}',
          ),
          // createWindow for copilot: new-window, set-option, send-keys.
          _buildOpenExecSession(stdout: '4\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: _doneMarker()),
          copilotSendKeys,
          // createWindow for opencode: new-window, set-option, send-keys.
          _buildOpenExecSession(stdout: '5\n${_doneMarker()}'),
          _buildOpenExecSession(stdout: _doneMarker()),
          openCodeSendKeys,
        ]);

        await service.detectInstalledAgentTools(session);
        await service.createWindow(
          session,
          'main',
          command: 'copilot --resume copilot-session',
          name: 'copilot',
        );
        await untilCalled(copilotSendKeys.close);
        await service.createWindow(
          session,
          'main',
          command: 'opencode --session ses_123',
          name: 'opencode',
        );
        await untilCalled(openCodeSendKeys.close);

        verify(
          () => client.execute(
            any(
              that: contains(
                "tmux -u send-keys -t 'main:4' "
                r"''\''github-copilot'\'' --resume copilot-session' Enter",
              ),
            ),
            pty: any(named: 'pty'),
          ),
        ).called(1);
        verify(
          () => client.execute(
            any(
              that: contains(
                "tmux -u send-keys -t 'main:5' "
                r"''\''opencode2'\'' --session ses_123' Enter",
              ),
            ),
            pty: any(named: 'pty'),
          ),
        ).called(1);
      });

      test(
        'createWindow does not inject a probe on cold cache for OpenCode',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 176);
          const service = TmuxService();
          addTearDown(() => service.clearCache(176));
          final sendKeys = _buildOpenExecSession(stdout: _doneMarker());
          _queueExec(client, [
            _buildOpenExecSession(stdout: '6\n${_doneMarker()}'),
            _buildOpenExecSession(stdout: _doneMarker()),
            sendKeys,
          ]);

          await service.createWindow(
            session,
            'main',
            command: 'opencode --session ses_cold',
            name: 'opencode',
          );
          await untilCalled(sendKeys.close);

          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u send-keys -t 'main:6' "
                  "'opencode --session ses_cold' Enter",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
        },
      );

      test(
        'createWindow does not tag Gemini CLI launches as agent windows',
        () async {
          // Gemini CLI support was removed: a window that launches `gemini`
          // is treated as a plain shell command, so no @flutty_agent_* window
          // options are written for it.
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final commandSession = _buildOpenExecSession(stdout: _doneMarker());
          _queueExec(client, [
            _buildOpenExecSession(stdout: '4\n${_doneMarker()}'),
            commandSession,
          ]);

          await service.createWindow(
            session,
            'main',
            command: 'gemini --resume gemini-session --yolo',
            name: 'gemini',
            workingDirectory: '/tmp/project',
          );
          await untilCalled(commandSession.close);

          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u new-window -P -F '#{window_index}' -t "
                  "'main' -c '/tmp/project' -n 'gemini'",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verifyNever(
            () => client.execute(
              any(that: contains('@flutty_agent_tool')),
              pty: any(named: 'pty'),
            ),
          );
          verify(
            () => client.execute(
              any(
                that: contains(
                  "tmux -u send-keys -t 'main:4' "
                  "'gemini --resume gemini-session --yolo' Enter",
                ),
              ),
              pty: any(named: 'pty'),
            ),
          ).called(1);
        },
      );

      test(
        'watchWindowChanges attaches with only reusable client flags',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final stdoutController = StreamController<Uint8List>();
          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            onWrite: (value) {
              if (value.startsWith('refresh-client ')) {
                scheduleMicrotask(
                  () => stdoutController.add(
                    _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                  ),
                );
              }
            },
          );
          _queueExec(client, [
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            controlSession,
          ]);

          final subscription = service
              .watchWindowChanges(
                session,
                'main',
                extraFlags: r'-S /tmp/socket -x 160 \; set status off',
              )
              .listen((_) {});
          addTearDown(() async {
            await subscription.cancel();
            await service.clearCache(1);
            await stdoutController.close();
          });
          await untilCalled(
            () => client.execute(
              any(that: contains('attach-session')),
              pty: any(named: 'pty'),
            ),
          );
          await untilCalled(() => controlSession.write(any()));

          final command =
              verify(
                    () => client.execute(
                      captureAny(that: contains('attach-session')),
                      pty: any(named: 'pty'),
                    ),
                  ).captured.single
                  as String;
          expect(
            command,
            contains(
              "/usr/bin/tmux -u -S '/tmp/socket' -CC attach-session -f "
              'ignore-size,no-output ',
            ),
          );
          expect(command, isNot(contains('set status off')));
        },
      );

      test(
        'clearCache detaches an active control-mode watcher before closing it',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 73);
          const service = TmuxService();
          final stdoutController = StreamController<Uint8List>();
          final writes = <String>[];
          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            onWrite: (value) {
              writes.add(value);
              if (value.startsWith('refresh-client ')) {
                scheduleMicrotask(
                  () => stdoutController.add(
                    _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                  ),
                );
              }
            },
          );
          _queueExec(client, [
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            controlSession,
          ]);

          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          addTearDown(() async {
            await subscription.cancel();
            await stdoutController.close();
          });
          await untilCalled(() => controlSession.write(any()));

          await service.clearCache(73);

          expect(writes, contains('detach-client -P\n\n'));
          verify(controlSession.close).called(1);
        },
      );

      test(
        'resubscribe replaces a disposing watcher and keeps shared ownership',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 76);
          const service = TmuxService();
          final closing = Completer<void>();
          final oldOutput = StreamController<Uint8List>();
          final newOutput = StreamController<Uint8List>();
          final oldControl = _buildInteractiveExecSession(
            stdoutController: oldOutput,
            stdinClose: closing.future,
          );
          final newControl = _buildInteractiveExecSession(
            stdoutController: newOutput,
          );
          final sessions = Queue<SSHSession>.from([
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            oldControl,
            newControl,
          ]);
          _stubExec(client, (_) async => sessions.removeFirst());
          final first = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          await untilCalled(() => oldControl.write(any()));
          await first.cancel();
          final events = <TmuxWindowChangeEvent>[];
          final replacementStream = service.watchWindowChanges(session, 'main');
          final replacement = replacementStream.listen(events.add);
          addTearDown(() async {
            if (!closing.isCompleted) closing.complete();
            await replacement.cancel();
            await service.clearCache(76);
            await oldOutput.close();
            await newOutput.close();
          });
          await untilCalled(() => newControl.write(any()));
          closing.complete();
          await untilCalled(oldControl.close);
          await Future<void>.delayed(Duration.zero);
          final sharedEvents = <TmuxWindowChangeEvent>[];
          final shared = service
              .watchWindowChanges(session, 'main')
              .listen(sharedEvents.add);
          newOutput.add(_utf8Bytes('%window-add @2\n'));
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(events, contains(isA<TmuxWindowReloadEvent>()));
          expect(sharedEvents, contains(isA<TmuxWindowReloadEvent>()));
          await shared.cancel();
          verifyNever(newControl.close);
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(3);
          expect(sessions, isEmpty);
        },
      );

      test(
        'clearCache waits for disposal that subscription cancel started',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 74);
          const service = TmuxService();
          final stdoutController = StreamController<Uint8List>();
          final stdinCloseCompleter = Completer<void>();
          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            stdinClose: stdinCloseCompleter.future,
            onWrite: (value) {
              if (value.startsWith('refresh-client ')) {
                scheduleMicrotask(
                  () => stdoutController.add(
                    _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                  ),
                );
              }
            },
          );
          _queueExec(client, [
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            controlSession,
          ]);

          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          addTearDown(() async {
            if (!stdinCloseCompleter.isCompleted) {
              stdinCloseCompleter.complete();
            }
            await subscription.cancel();
            await stdoutController.close();
          });
          await untilCalled(() => controlSession.write(any()));

          await subscription.cancel();
          await Future<void>.delayed(Duration.zero);

          var clearCacheCompleted = false;
          final clearCacheFuture = service.clearCache(74).then((_) {
            clearCacheCompleted = true;
          });
          await Future<void>.delayed(Duration.zero);

          expect(clearCacheCompleted, isFalse);

          stdinCloseCompleter.complete();
          await clearCacheFuture;

          expect(clearCacheCompleted, isTrue);
          verify(controlSession.close).called(1);
        },
      );

      test(
        'clearCache waits for a starting watcher and detaches it after open',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 75);
          const service = TmuxService();
          final stdoutController = StreamController<Uint8List>.broadcast();
          final controlOpenCompleter = Completer<SSHSession>();
          final writes = <String>[];
          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            onWrite: writes.add,
          );
          var executeCalls = 0;

          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) {
                executeCalls += 1;
                final command = invocation.positionalArguments.single as String;
                if (command.contains('command -v tmux')) {
                  return Future.value(
                    _buildOpenExecSession(
                      stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
                    ),
                  );
                }
                expect(command, contains('attach-session'));
                return controlOpenCompleter.future;
              });

          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          addTearDown(() async {
            if (!controlOpenCompleter.isCompleted) {
              controlOpenCompleter.complete(controlSession);
            }
            await subscription.cancel();
            await stdoutController.close();
          });
          await untilCalled(
            () => client.execute(
              any(that: contains('attach-session')),
              pty: any(named: 'pty'),
            ),
          );

          var clearCacheCompleted = false;
          final clearCacheFuture = service.clearCache(75).then((_) {
            clearCacheCompleted = true;
          });
          await Future<void>.delayed(Duration.zero);

          expect(clearCacheCompleted, isFalse);

          controlOpenCompleter.complete(controlSession);
          await clearCacheFuture;

          expect(clearCacheCompleted, isTrue);
          expect(writes, ['detach-client -P\n\n']);
          expect(executeCalls, 2);
          verify(controlSession.close).called(1);
          verifyNever(() => controlSession.stdout);
          expect(TmuxService.hasConnectionStateForTesting(75), isFalse);
        },
      );

      test('selectWindow ignores the target window redraw activity', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 1070);
        // The grace period runs on the service's clock, so a loaded machine
        // that stalls between these calls cannot end it early.
        var now = DateTime(2026, 11, 30);
        final service = TmuxService(now: () => now);
        const sep = tmuxWindowFieldSeparator;
        var listCalls = 0;
        final redrawActivity = DateTime.now().millisecondsSinceEpoch ~/ 1000;

        String windowLine(int activity) => [
          '1',
          'shell',
          '0',
          'zsh',
          '/home/user/project',
          '',
          'shell',
          '$activity',
          'zsh',
          '',
          '@2',
          '',
          '',
          '',
          '',
        ].join(sep);

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              if (command.contains('command -v tmux')) {
                return _buildOpenExecSession(
                  stdout: '/usr/bin/tmux\n${_doneMarker()}',
                );
              }
              if (command.contains('list-windows')) {
                listCalls += 1;
                final activity = listCalls < 4
                    ? redrawActivity
                    : redrawActivity + 1;
                final reportedActivity = listCalls == 1 ? 100 : activity;
                return _buildOpenExecSession(
                  stdout: '${windowLine(reportedActivity)}\n${_doneMarker()}',
                );
              }
              return _buildOpenExecSession(stdout: _doneMarker());
            });
        addTearDown(() => service.clearCache(session.connectionId));

        final beforeSwitch = await service.listWindows(session, 'main');
        expect(beforeSwitch.single.lastActivityEpochSeconds, 100);

        await service.selectWindow(session, 'main', 1, windowId: '@2');
        final afterRedraw = await service.listWindows(session, 'main');
        expect(afterRedraw.single.lastActivityEpochSeconds, 100);

        now = now.add(const Duration(seconds: 2));
        final afterGracePeriod = await service.listWindows(session, 'main');
        expect(afterGracePeriod.single.lastActivityEpochSeconds, 100);

        final afterRealOutput = await service.listWindows(session, 'main');
        expect(
          afterRealOutput.single.lastActivityEpochSeconds,
          redrawActivity + 1,
        );
      });

      for (final scenario in [
        'slow command',
        'snapshot during slow command',
        'new activity within grace period',
        'first activity after grace period',
        'failed command',
        'cleared connection',
        'unknown baseline',
        'stable window ID',
        'switch to another window',
        'repeat selection',
        'failed repeat selection',
        'closed window',
        'obsolete activity',
      ]) {
        test('selectWindow redraw suppression handles $scenario', () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 1071);
          // The grace period runs in real time from the moment the command
          // completes. Only the scenario that waits for it to end uses a
          // short one; in the others a stalled machine must not end it
          // before the assertions run.
          final service = TmuxService(
            windowSwitchActivityGracePeriod:
                scenario == 'first activity after grace period'
                ? const Duration(milliseconds: 100)
                : const Duration(hours: 1),
          );
          final selectOpened = Completer<void>();
          final selectResult = Completer<SSHSession>();
          var activity = scenario == 'unknown baseline' ? null : 100;
          var targetIndex = 1;
          var otherActivity = 0;
          var includeTarget = true;
          final unknownBaseline = activity == null;
          String windowLine(int index, String id, int? timestamp) => [
            '$index',
            'shell',
            '0',
            'zsh',
            '/home/user/project',
            '',
            'shell',
            if (timestamp == null) '' else '$timestamp',
            'zsh',
            '',
            id,
            '',
            '',
            '',
            '',
          ].join(tmuxWindowFieldSeparator);
          _stubExec(client, (command) async {
            if (command.contains('command -v tmux')) {
              return _buildOpenExecSession(
                stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
              );
            }
            if (command.contains('select-window')) {
              if (selectOpened.isCompleted) {
                final failedRepeat =
                    scenario == 'failed repeat selection' &&
                    command.contains("'@2'");
                return _buildOpenExecSession(
                  stdout: _doneMarker(failedRepeat ? 1 : 0),
                );
              }
              selectOpened.complete();
              return selectResult.future;
            }
            if (command.contains('list-windows')) {
              return _buildOpenExecSession(
                stdout:
                    '${includeTarget ? '${windowLine(targetIndex, '@2', activity)}\n' : ''}'
                    '${windowLine(2, '@3', otherActivity == 0 ? activity : otherActivity)}\n${_doneMarker()}',
              );
            }
            return _buildOpenExecSession(stdout: _doneMarker());
          });
          addTearDown(() => service.clearCache(session.connectionId));
          await service.listWindows(session, 'main');
          final switching = service.selectWindow(
            session,
            'main',
            1,
            windowId: '@2',
          );
          await selectOpened.future;
          Future<void>? overlappingSwitch;
          if (scenario == 'switch to another window') {
            // Request another target before the first command completes. The
            // service must retain both baselines while serializing selections.
            overlappingSwitch = service.selectWindow(
              session,
              'main',
              2,
              windowId: '@3',
            );
            otherActivity = 300;
          }
          if (scenario.contains('slow command')) {
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          activity = 200;
          if (scenario == 'snapshot during slow command') {
            final during = await service.listWindows(session, 'main');
            expect(during.first.lastActivityEpochSeconds, 100);
            expect(during.last.lastActivityEpochSeconds, 200);
          }
          final failed = scenario == 'failed command';
          final switchExpectation = failed
              ? expectLater(switching, throwsA(isA<TmuxCommandException>()))
              : switching;
          selectResult.complete(
            _buildOpenExecSession(stdout: _doneMarker(failed ? 1 : 0)),
          );
          await switchExpectation;
          await overlappingSwitch;
          if (scenario == 'cleared connection') {
            await service.clearCache(session.connectionId);
            expect(
              TmuxService.hasConnectionStateForTesting(session.connectionId),
              isFalse,
            );
          }
          if (scenario == 'first activity after grace period') {
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          if (scenario == 'stable window ID') targetIndex = 7;
          final shouldPreserve =
              !failed &&
              scenario != 'cleared connection' &&
              scenario != 'first activity after grace period';
          final after = await service.listWindows(session, 'main');
          expect(
            after.first.lastActivityEpochSeconds,
            shouldPreserve ? (unknownBaseline ? null : 100) : 200,
          );
          expect(
            after.last.lastActivityEpochSeconds,
            scenario == 'switch to another window' ? 100 : 200,
          );
          if (scenario == 'closed window') {
            includeTarget = false;
            expect(await service.listWindows(session, 'main'), hasLength(1));
            includeTarget = true;
            final replacement = await service.listWindows(session, 'main');
            expect(replacement.first.lastActivityEpochSeconds, 200);
          }
          if (scenario.contains('repeat selection')) {
            await service.selectWindow(session, 'main', 2, windowId: '@3');
            final repeat = service.selectWindow(
              session,
              'main',
              1,
              windowId: '@2',
            );
            if (scenario == 'failed repeat selection') {
              await expectLater(repeat, throwsA(isA<TmuxCommandException>()));
            } else {
              await repeat;
            }
            // An active-flag snapshot may still carry the first redraw timestamp.
            final unchanged = await service.listWindows(session, 'main');
            expect(unchanged.first.lastActivityEpochSeconds, 100);
          }
          activity = 201;
          final nextOutput = await service.listWindows(session, 'main');
          expect(
            nextOutput.first.lastActivityEpochSeconds,
            scenario == 'repeat selection' ? 100 : 201,
          );
          // A newer timestamp after the redraw is real activity, even inside grace.
          activity = 202;
          final realOutput = await service.listWindows(session, 'main');
          expect(realOutput.first.lastActivityEpochSeconds, 202);
          if (scenario == 'obsolete activity') {
            activity = 200;
            final staleSnapshot = await service.listWindows(session, 'main');
            expect(staleSnapshot.first.lastActivityEpochSeconds, 200);
          }
        });
      }

      for (final selectFails in [false, true]) {
        test('selectWindow filters control snapshots, fails=$selectFails', () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 70);
          const service = TmuxService();
          final stdoutController = StreamController<Uint8List>();
          final writes = <String>[];
          final snapshots = <TmuxWindowSnapshotEvent>[];
          var failNextSelect = selectFails;
          var redrawActivity = 200;
          String windowLine(int activity) => [
            '2',
            'shell',
            '1',
            'zsh',
            '/tmp',
            '*',
            'shell',
            '$activity',
            'zsh',
            '',
            '@2',
            '',
            '',
            '',
            '',
          ].join(tmuxWindowFieldSeparator);
          void emitSnapshot(int activity) {
            final refresh = writes.firstWhere(
              (value) => value.startsWith('refresh-client '),
            );
            final name = RegExp(r"flutty-[^:'\s]+")
                .firstMatch(refresh)!
                .group(0)!;
            stdoutController.add(
              _utf8Bytes(
                '%subscription-changed $name \$1 @2 2 %2 : ${windowLine(activity)}\n',
              ),
            );
          }

          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            onWrite: (value) {
              writes.add(value);
              if (value.startsWith('refresh-client ') ||
                  value.startsWith('select-window ')) {
                scheduleMicrotask(() {
                  final selecting = value.startsWith('select-window ');
                  if (selecting) emitSnapshot(redrawActivity);
                  final marker = selecting && failNextSelect
                      ? '%error'
                      : '%end';
                  stdoutController.add(
                    _utf8Bytes('%begin 1 1 1\n$marker 1 1 1\n'),
                  );
                  if (selecting) failNextSelect = false;
                });
              }
            },
          );
          _stubExec(client, (command) async {
            if (command.contains('list-windows')) {
              return _buildOpenExecSession(
                stdout: '${windowLine(100)}\n${_doneMarker()}',
              );
            }
            if (command.contains('command -v tmux')) {
              return _buildOpenExecSession(
                stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
              );
            }
            expect(command, contains('attach-session'));
            return controlSession;
          });
          final baseline = await service.listWindows(session, 'main');
          expect(baseline.single.lastActivityEpochSeconds, 100);
          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((event) {
                if (event is TmuxWindowSnapshotEvent) snapshots.add(event);
              });
          addTearDown(() async {
            await subscription.cancel();
            await service.clearCache(session.connectionId);
            await stdoutController.close();
          });
          await untilCalled(() => controlSession.write(any()));
          final switching = service.selectWindow(session, 'main', 2);
          if (selectFails) {
            await expectLater(switching, throwsA(isA<TmuxCommandException>()));
          } else {
            await switching;
          }
          await Future<void>.delayed(Duration.zero);
          expect(snapshots.first.window.lastActivityEpochSeconds, 100);
          if (selectFails) {
            expect(
              snapshots.map((event) => event.window.lastActivityEpochSeconds),
              [100, 200],
            );
            // The restored timestamp must also become the next switch's baseline.
            redrawActivity = 201;
            await service.selectWindow(session, 'main', 2);
            await Future<void>.delayed(Duration.zero);
            expect(snapshots.last.window.lastActivityEpochSeconds, 200);
          }
          emitSnapshot(202);
          await Future<void>.delayed(Duration.zero);
          expect(snapshots.last.window.lastActivityEpochSeconds, 202);
          expect(writes, contains("select-window -t 'main':2\n"));
          verifyNever(
            () => client.execute(
              any(that: contains('select-window')),
              pty: any(named: 'pty'),
            ),
          );
        });
      }

      test(
        'createWindow falls back to exec while watcher open is pending',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 4010);
          const service = TmuxService();
          final opening = Completer<SSHSession>();
          final watcherStarted = Completer<void>();
          final commands = <String>[];
          _stubExec(client, (command) async {
            commands.add(command);
            if (command.contains('command -v tmux')) {
              return _buildOpenExecSession(
                stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
              );
            }
            if (command.contains('-CC attach-session')) {
              watcherStarted.complete();
              return opening.future;
            }
            return _buildOpenExecSession(stdout: '4\n${_doneMarker()}');
          });
          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          await watcherStarted.future;
          await service.createWindow(session, 'main', command: 'echo ready');
          await pumpEventQueue();
          expect(
            commands.where((command) => command.contains('new-window')),
            hasLength(1),
          );
          expect(
            commands.where((command) => command.contains('send-keys')),
            hasLength(1),
          );
          expect(
            commands.singleWhere((command) => command.contains('send-keys')),
            contains("send-keys -t 'main:4' 'echo ready' Enter"),
          );
          final cleanup = service.clearCache(session.connectionId);
          final lateChannel = _buildOpenExecSession();
          opening.complete(lateChannel);
          await cleanup;
          await subscription.cancel();
          verify(lateChannel.close).called(1);
          expect(
            TmuxService.hasConnectionStateForTesting(session.connectionId),
            isFalse,
          );
        },
      );

      test('a line on stderr does not stop the periodic refresh', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 75);
        var now = DateTime(2026);
        final service = TmuxService(
          now: () => now,
          isAppForeground: () => true,
        );
        final stdoutController = StreamController<Uint8List>();
        final controlSession = _buildInteractiveExecSession(
          stdoutController: stdoutController,
          stderr: 'a notice from the server\n',
          onWrite: (_) =>
              stdoutController.add(_utf8Bytes('%begin 2 1 1\n%end 2 1 1\n')),
        );
        _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          controlSession,
        ]);
        final level = UserEngagementMonitor.instance.level;
        final events = <TmuxWindowChangeEvent>[];
        await withClock(Clock(() => now), () async {
          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen(events.add);
          addTearDown(() async {
            level.value = UserEngagement.interacting;
            await subscription.cancel();
            await service.clearCache(75);
            await stdoutController.close();
          });
          await untilCalled(() => controlSession.write(any()));
          await pumpEventQueue();
          expect(events, isEmpty);

          // A change of level runs a check that is due without waiting for it.
          now = now.add(const Duration(seconds: 10));
          level.value = UserEngagement.watching;
          await Future<void>.delayed(const Duration(milliseconds: 250));
        });

        expect(events, [isA<TmuxWindowReloadEvent>()]);
      });

      test('control replies are not shifted by the attach block', () async {
        // Before the flags field was read, the attach block completed the
        // subscription request, so the subscription's real reply completed the
        // next queued command (`new-window`) with no output and the launch fell
        // back to the session target.
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 74);
        const service = TmuxService();
        final stdoutController = StreamController<Uint8List>();
        final writes = <String>[];
        final controlSession = _buildInteractiveExecSession(
          stdoutController: stdoutController,
          onWrite: (value) {
            writes.add(value);
            // tmux answers in order: the subscription reply lands while the
            // `new-window` written right after it is still waiting for its own.
            final (reply, delay) = value.startsWith('refresh-client ')
                ? (
                    '%begin 2 1 1\n%end 2 1 1\n',
                    const Duration(milliseconds: 20),
                  )
                : value.startsWith('new-window ')
                ? (
                    '%begin 2 2 1\n4\n%end 2 2 1\n',
                    const Duration(milliseconds: 40),
                  )
                : ('%begin 2 3 1\n%end 2 3 1\n', Duration.zero);
            Timer(delay, () {
              if (!stdoutController.isClosed) {
                stdoutController.add(_utf8Bytes(reply));
              }
            });
          },
        );
        _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          controlSession,
        ]);
        final subscription = service
            .watchWindowChanges(session, 'main')
            .listen((_) {});
        addTearDown(() async {
          await subscription.cancel();
          await service.clearCache(74);
          await stdoutController.close();
        });
        await untilCalled(() => controlSession.write(any()));

        await service.createWindow(session, 'main', command: 'claude');

        expect(writes, contains("send-keys -t 'main:4' 'claude' Enter\n"));
        expect(
          isTmuxControlBlockFromClient('%begin 1791181519 283 0'),
          isFalse,
        );
        expect(isTmuxControlBlockFromClient('%begin 1791181520 289 1'), isTrue);
        expect(isTmuxControlBlockFromClient('%end 1'), isTrue);
      });

      test('createWindow uses an active control-mode watcher', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 71);
        const service = TmuxService();
        final stdoutController = StreamController<Uint8List>();
        final writes = <String>[];
        final controlSession = _buildInteractiveExecSession(
          stdoutController: stdoutController,
          onWrite: (value) {
            writes.add(value);
            if (value.startsWith('refresh-client ')) {
              scheduleMicrotask(
                () => stdoutController.add(
                  _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                ),
              );
            } else if (value.startsWith('new-window ')) {
              scheduleMicrotask(
                () => stdoutController.add(
                  _utf8Bytes('%begin 1 1 1\n4\n%end 1 1 1\n'),
                ),
              );
            } else if (value.startsWith('set-option ')) {
              // tmux reads a control-mode line verbatim: `\;` is a literal
              // argument and `;` starts another command, so anything but
              // `set-option -w -t <target> <option> <value>` is an error.
              final ok = _tmuxControlArgs(value).length == 6;
              scheduleMicrotask(
                () => stdoutController.add(
                  _utf8Bytes(
                    ok
                        ? '%begin 1 1 1\n%end 1 1 1\n'
                        : '%begin 1 1 1\ntoo many arguments\n%error 1 1 1\n',
                  ),
                ),
              );
            } else if (value.startsWith('send-keys ')) {
              scheduleMicrotask(
                () => stdoutController.add(
                  _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                ),
              );
            }
          },
        );
        _queueExec(client, [
          _buildOpenExecSession(stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}'),
          controlSession,
        ]);

        final subscription = service
            .watchWindowChanges(session, 'main')
            .listen((_) {});
        await untilCalled(() => controlSession.write(any()));

        await service.createWindow(
          session,
          'main',
          command: 'copilot --resume copilot-session --allow-all-tools',
          name: 'copilot',
          workingDirectory: '/tmp/project',
        );

        expect(
          writes.where((write) => write.startsWith('set-option ')).toList(),
          [
            "set-option -w -t 'main:4' @flutty_agent_tool 'copilot'\n",
            "set-option -w -t 'main:4' @flutty_agent_session_id 'copilot-session'\n",
            "set-option -w -t 'main:4' @flutty_agent_session_confidence 'high'\n",
            predicate<String>(
              (write) => write.startsWith(
                "set-option -w -t 'main:4' @flutty_agent_session_updated_at ",
              ),
            ),
          ],
        );

        expect(
          writes,
          contains(
            "new-window -P -F '#{window_index}' -t 'main' "
            "-c '/tmp/project' -n 'copilot'\n",
          ),
        );
        expect(
          writes,
          contains(
            "send-keys -t 'main:4' "
            "'copilot --resume copilot-session --allow-all-tools' Enter\n",
          ),
        );
        verifyNever(
          () => client.execute(
            any(that: contains('new-window')),
            pty: any(named: 'pty'),
          ),
        );

        await subscription.cancel();
        await stdoutController.close();
      });

      test(
        'listWindows uses an active control-mode watcher during exec backoff',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 72);
          const service = TmuxService();
          const sep = tmuxWindowFieldSeparator;
          final stdoutController = StreamController<Uint8List>();
          final writes = <String>[];
          final windowLine = [
            '1',
            'fresh',
            '1',
            'nvim',
            '/tmp/project',
            '*',
            'fresh-title',
            '200',
            'nvim',
            '',
            '@9',
          ].join(sep);
          final controlSession = _buildInteractiveExecSession(
            stdoutController: stdoutController,
            onWrite: (value) {
              writes.add(value);
              if (value.startsWith('refresh-client ')) {
                scheduleMicrotask(
                  () => stdoutController.add(
                    _utf8Bytes('%begin 1 1 1\n%end 1 1 1\n'),
                  ),
                );
              } else if (value.startsWith('list-windows ')) {
                scheduleMicrotask(
                  () => stdoutController.add(
                    _utf8Bytes('%begin 2 1 1\n$windowLine\n%end 2 1 1\n'),
                  ),
                );
              }
            },
          );
          var executeCalls = 0;

          _stubExec(client, (_) async {
            executeCalls += 1;
            if (executeCalls == 1) {
              return _buildOpenExecSession(
                stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
              );
            }
            if (executeCalls == 2) {
              return controlSession;
            }
            if (executeCalls == 3) {
              return Future<SSHSession>.error(
                SSHChannelOpenError(2, 'open failed'),
              );
            }
            throw StateError('Unexpected SSH exec call $executeCalls');
          });

          final subscription = service
              .watchWindowChanges(session, 'main')
              .listen((_) {});
          addTearDown(() async {
            await service.clearCache(72);
            await subscription.cancel();
            await stdoutController.close();
          });
          await untilCalled(() => controlSession.write(any()));
          await Future<void>.delayed(Duration.zero);

          await expectLater(
            service.foregroundSessionNameOrThrow(session),
            throwsA(isA<SSHChannelOpenError>()),
          );
          expect(TmuxService.hasExecChannelBackoffEntry(72), isTrue);

          final windows = await service.listWindows(session, 'main');

          expect(windows, hasLength(1));
          expect(windows.single.name, 'fresh');
          expect(windows.single.id, '@9');
          expect(
            writes,
            contains(
              predicate<String>((value) => value.startsWith('list-windows ')),
            ),
          );
          expect(executeCalls, 3);
        },
      );

      const service = TmuxService();
      for (final (name, action, flags, id, command) in [
        (
          'selectWindow completes when stdout stays open after the done marker',
          service.selectWindow,
          null,
          null,
          "tmux -u select-window -t 'main':2",
        ),
        (
          'selectWindow uses only reusable client flags when provided',
          service.selectWindow,
          r'-S /tmp/socket -x 160 \; set status off',
          null,
          "tmux -u -S '/tmp/socket' select-window -t 'main':2",
        ),
        (
          'selectWindow targets stable window IDs when provided',
          service.selectWindow,
          null,
          '@12',
          "tmux -u select-window -t '@12'",
        ),
        (
          'killWindow targets stable window IDs when provided',
          service.killWindow,
          null,
          '@12',
          "tmux -u kill-window -t '@12'",
        ),
        (
          'killWindow waits for the done marker so failures can surface',
          service.killWindow,
          null,
          null,
          "tmux -u kill-window -t 'main':2",
        ),
      ]) {
        test(name, () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          final execSession = _buildOpenExecSession(stdout: _doneMarker());
          _stubExec(client, (_) async => execSession);
          await action(session, 'main', 2, extraFlags: flags, windowId: id);
          verify(
            () => client.execute(
              any(that: contains(command)),
              pty: any(named: 'pty'),
            ),
          ).called(1);
          verify(execSession.close).called(1);
        });
      }

      test('killWindow propagates missing marker failures', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService();
        final execSession = _buildClosedExecSession(stdout: 'tmux failed\n');

        _stubExec(client, (_) async => execSession);

        await expectLater(
          service.killWindow(session, 'main', 2),
          throwsA(
            isA<TmuxCommandException>().having(
              (error) => error.message,
              'message',
              contains('closed before tmux command completed'),
            ),
          ),
        );
        verify(execSession.close).called(1);
      });

      test('killWindow propagates non-zero tmux command exit status', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService();
        final execSession = _buildOpenExecSession(stdout: _doneMarker(1));

        _stubExec(client, (_) async => execSession);

        await expectLater(
          service.killWindow(session, 'main', 2),
          throwsA(
            isA<TmuxCommandException>().having(
              (error) => error.message,
              'message',
              contains('exit status 1'),
            ),
          ),
        );
        verify(execSession.close).called(1);
      });

      test('detectInstalledAgentTools propagates output timeouts', () async {
        final client = _MockSshClient();
        final session = _buildSession(client);
        const service = TmuxService(
          execOutputTimeout: Duration(milliseconds: 1),
        );
        final execSession = _buildOpenExecSession();

        _stubExec(client, (_) async => execSession);

        await expectLater(
          service.detectInstalledAgentTools(session),
          throwsA(isA<TimeoutException>()),
        );
        verify(execSession.close).called(1);
      });

      test(
        'detectInstalledAgentTools reports EOF before marker separately',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final execSession = _buildClosedExecSession(
            stdout: 'partial output\n',
          );

          _stubExec(client, (_) async => execSession);

          await expectLater(
            service.detectInstalledAgentTools(session),
            throwsA(isA<TmuxCommandException>()),
          );
          verify(execSession.close).called(1);
        },
      );

      test(
        'detectInstalledAgentTools parses output before an open stdout hangs',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client);
          const service = TmuxService();
          final execSession = _buildOpenExecSession(
            stdout: '/opt/homebrew/bin/claude\n${_doneMarker()}',
          );

          _stubExec(client, (_) async => execSession);

          final tools = await service.detectInstalledAgentTools(session);

          expect(tools, {AgentLaunchTool.claudeCode});
          verify(execSession.close).called(1);
        },
      );
    });

    group('decideTmuxHeartbeatAction', () {
      const heartbeat = Duration(seconds: 5);

      test('noop while control-mode notifications are flowing', () {
        for (final silence in [
          Duration.zero,
          const Duration(milliseconds: 4999),
        ]) {
          expect(
            decideTmuxHeartbeatAction(
              silence: silence,
              heartbeatInterval: heartbeat,
            ),
            TmuxControlHeartbeatAction.noop,
          );
        }
      });

      test('synthesizes a refresh once the channel has been silent for the '
          'heartbeat interval', () {
        for (final silence in [
          heartbeat,
          const Duration(seconds: 20),
          const Duration(minutes: 5),
        ]) {
          expect(
            decideTmuxHeartbeatAction(
              silence: silence,
              heartbeatInterval: heartbeat,
            ),
            TmuxControlHeartbeatAction.refresh,
          );
        }
      });
    });

    group('tmuxCommandNeedsLoginProfile', () {
      test(
        'pure server query/control commands do not need the login profile',
        () {
          for (final command in <String>[
            'tmux -u list-clients',
            'tmux -u select-window -t work:2',
            'tmux -u display-message -p "#{client_name}"',
            'tmux -u list-windows -t work',
            'tmux -u has-session -t work',
            'tmux -u refresh-client',
            'tmux -u show-options -g',
          ]) {
            expect(
              tmuxCommandNeedsLoginProfile(command),
              isFalse,
              reason: command,
            );
          }
        },
      );

      test('shell-spawning commands still need the login profile', () {
        for (final command in <String>[
          'tmux -u new-window -t work',
          'tmux -u new-session -s work',
          'tmux -u split-window -t work:1',
          'tmux -u run-shell "echo hi"',
          'tmux -u if-shell "true" "display ok"',
          'tmux -u respawn-pane -t work:1',
        ]) {
          expect(
            tmuxCommandNeedsLoginProfile(command),
            isTrue,
            reason: command,
          );
        }
      });

      test('non-tmux and binary-resolving commands keep the login profile', () {
        for (final command in <String>[
          // Agent-tool detection resolves CLIs via command -v inside an
          // interactive shell, which needs ~/.zprofile's PATH (Homebrew) sourced
          // by the outer shell.
          r'''SH="${SHELL:-/bin/sh}"; "$SH" -ic 'for c in claude codex; do command -v "$c"; done' || true''',
          // Foreground-client check: process-tree walk with shell substitution.
          r'sep=$(printf "\037"); tmux -u list-clients -F "#{client_pid}"',
          // Theme refresh with a client-report subshell.
          r'tmux -u set-option -p -t "%1" pane-colours[0] "#fff"; clients=$(tmux -u list-clients)',
          'which tmux',
        ]) {
          expect(
            tmuxCommandNeedsLoginProfile(command),
            isTrue,
            reason: command,
          );
        }
      });
    });

    group('channel backoff helpers', () {
      test('identifies transient channel-open failures', () {
        expect(
          shouldBackOffTmuxExecChannelAfterFailure(
            SSHChannelOpenError(2, 'open failed'),
          ),
          isTrue,
        );
        expect(
          shouldUseCachedTmuxWindowsAfterListFailure(
            SSHChannelOpenError(2, 'open failed'),
          ),
          isTrue,
        );
        expect(
          shouldBackOffTmuxExecChannelAfterFailure(StateError('tmux missing')),
          isFalse,
        );
      });

      test('backs off control restarts more slowly after channel failures', () {
        expect(
          resolveTmuxControlRestartDelay(0, channelOpenFailure: false),
          const Duration(seconds: 1),
        );
        expect(
          resolveTmuxControlRestartDelay(0, channelOpenFailure: true),
          const Duration(seconds: 5),
        );
        expect(
          resolveTmuxControlRestartDelay(2, channelOpenFailure: true),
          const Duration(seconds: 20),
        );
        expect(
          resolveTmuxControlRestartDelay(4, channelOpenFailure: true),
          const Duration(seconds: 30),
        );
      });

      test('uses capped exec channel cooldowns', () {
        expect(
          resolveTmuxExecChannelBackoffDelay(1),
          const Duration(seconds: 2),
        );
        expect(
          resolveTmuxExecChannelBackoffDelay(2),
          const Duration(seconds: 4),
        );
        expect(
          resolveTmuxExecChannelBackoffDelay(6),
          const Duration(seconds: 30),
        );
      });
    });

    group('clearCache lifecycle', () {
      // Connection IDs 60-69 reserved for this group to avoid static-cache
      // collisions with other groups in the same test run.

      for (final pathProbe in [true, false]) {
        for (final openingPending in [true, false]) {
          for (final fails in [true, false]) {
            test('clear pending ${pathProbe ? 'path' : 'windows'} '
                '${openingPending ? 'open' : 'output'}, fails=$fails', () async {
              const service = TmuxService();
              final client = _MockSshClient();
              final session = _buildSession(client, connectionId: 4000);
              final otherClient = _MockSshClient();
              final other = _buildSession(otherClient, connectionId: 4001);
              when(() => otherClient.execute(any(), pty: any(named: 'pty')))
                  .thenAnswer(
                    (_) async => _buildOpenExecSession(
                      stdout: '/usr/bin/codex\n${_doneMarker()}',
                    ),
                  );
              await service.detectInstalledAgentTools(other);
              final opening = Completer<SSHSession>();
              final output = StreamController<Uint8List>();
              final exec = _buildOpenExecSession();
              when(() => exec.stdout).thenAnswer((_) => output.stream);
              when(() => client.execute(any(), pty: any(named: 'pty')))
                  .thenAnswer((_) => opening.future);
              final request = pathProbe
                  ? service.foregroundSessionNameOrThrow(session)
                  : service.listWindows(session, 'main');
              final result = pathProbe || openingPending || fails
                  ? expectLater(
                      request,
                      throwsA(
                        pathProbe || !fails
                            ? isA<TmuxCommandException>()
                            : isA<SSHChannelOpenError>(),
                      ),
                    )
                  : expectLater(request, completion(isA<List<TmuxWindow>>()));
              await untilCalled(
                () => client.execute(any(), pty: any(named: 'pty')),
              );
              if (!openingPending) {
                opening.complete(exec);
                await untilCalled(() => exec.stdout);
              }
              await service.clearCache(session.connectionId);
              expect(TmuxService.hasConnectionStateForTesting(4000), isFalse);
              if (openingPending) {
                if (fails) {
                  opening.completeError(SSHChannelOpenError(2, 'open failed'));
                } else {
                  opening.complete(exec);
                }
              } else if (fails) {
                output.addError(SSHChannelOpenError(2, 'output failed'));
              } else {
                output.add(
                  _utf8Bytes(
                    pathProbe
                        ? 'zsh\n/usr/bin/tmux\n${_doneMarker()}'
                        : '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
                  ),
                );
              }
              await result;
              await pumpEventQueue();
              expect(TmuxService.hasConnectionStateForTesting(4000), isFalse);
              expect(TmuxService.hasTmuxPathCacheEntry(4000), isFalse);
              expect(TmuxService.hasWindowSnapshotCacheEntry(4000), isFalse);
              expect(TmuxService.hasExecChannelBackoffEntry(4000), isFalse);
              expect(
                TmuxService.hasInstalledAgentToolsCacheEntry(4001),
                isTrue,
              );
              if (!openingPending || !fails) verify(exec.close).called(1);
              if (!openingPending) await output.close();
              await service.clearCache(other.connectionId);
            });
          }
        }
      }

      test('read-only calls after clearCache leave no connection state', () async {
        const service = TmuxService();
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 4003);
        _stubExec(
          client,
          (_) async => _buildOpenExecSession(
            stdout:
                '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
          ),
        );
        await service.listWindows(session, 'main');
        await service.clearCache(session.connectionId);

        service
          ..deferExecsForRedraw(session, const Duration(seconds: 1))
          ..invalidateInstalledAgentTools(session.connectionId);

        expect(TmuxService.hasConnectionStateForTesting(4003), isFalse);
      });

      test('late metadata open failure cannot schedule recovery after clear', () async {
        const service = TmuxService(
          agentSessionMetadataRefreshDebounce: Duration.zero,
        );
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 4002);
        final metadataOpen = Completer<SSHSession>();
        final metadataStarted = Completer<void>();
        _stubExec(client, (command) async {
          if (_isCopilotMetadataCommand(command)) {
            metadataStarted.complete();
            return metadataOpen.future;
          }
          return _buildOpenExecSession(
            stdout:
                '${_tmuxWindowLine(id: '@42', panePid: 42)}\n${_doneMarker()}',
          );
        });
        await service.listWindows(session, 'main');
        await metadataStarted.future;
        await service.clearCache(session.connectionId);
        metadataOpen.completeError(SSHChannelOpenError(2, 'open failed'));
        await pumpEventQueue();
        expect(TmuxService.hasConnectionStateForTesting(4002), isFalse);
        expect(TmuxService.hasExecChannelBackoffEntry(4002), isFalse);
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
      });

      test('clears installed agent tools cache so subsequent call re-probes SSH', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 60);
        const service = TmuxService();

        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) async => _buildOpenExecSession(
            stdout: '/opt/homebrew/bin/claude\n${_doneMarker()}',
          ),
        );

        // Seed the agent-tools cache.
        final first = await service.detectInstalledAgentTools(session);
        expect(first, {AgentLaunchTool.claudeCode});
        expect(TmuxService.hasInstalledAgentToolsCacheEntry(60), isTrue);

        // Clear and verify the cache entry is gone.
        await service.clearCache(60);
        expect(TmuxService.hasInstalledAgentToolsCacheEntry(60), isFalse);

        // A subsequent call must re-probe via SSH rather than serve stale data.
        final second = await service.detectInstalledAgentTools(session);
        expect(second, {AgentLaunchTool.claudeCode});
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
      });

      test(
        'clears tmux path cache so subsequent path probe is re-issued',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 61);
          const service = TmuxService();
          // foregroundSessionNameOrThrow issues two SSH execs: (1) the path
          // probe and (2) the list-clients command. A second call skips the
          // probe.
          final execQueue = Queue<SSHSession>.of([
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            _buildOpenExecSession(stdout: '1\n${_doneMarker()}'),
            // After clearCache a fresh path probe is issued again.
            _buildOpenExecSession(
              stdout: 'zsh\n/usr/bin/tmux\n${_doneMarker()}',
            ),
            _buildOpenExecSession(stdout: '1\n${_doneMarker()}'),
          ]);
          _stubExec(client, (_) async => execQueue.removeFirst());

          // Seed the path cache via a method that calls _cacheTmuxPath.
          await service.foregroundSessionNameOrThrow(session);
          expect(TmuxService.hasTmuxPathCacheEntry(61), isTrue);

          // Clear and verify the cache entry is gone.
          await service.clearCache(61);
          expect(TmuxService.hasTmuxPathCacheEntry(61), isFalse);

          // A subsequent call must re-probe the tmux binary path.
          await service.foregroundSessionNameOrThrow(session);
          expect(TmuxService.hasTmuxPathCacheEntry(61), isTrue);
          verify(
            () => client.execute(
              any(that: contains('command -v tmux')),
              pty: any(named: 'pty'),
            ),
          ).called(2);
        },
      );

      test(
        'clears window snapshot cache so stale windows are not served',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 62);
          const service = TmuxService();
          const sep = tmuxWindowFieldSeparator;
          final windowLine = [
            '0',
            'editor',
            '1',
            'nvim',
            '/home/user/project',
            '*',
            'editor',
            '200',
            'nvim',
            '',
            '@1',
          ].join(sep);

          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
            (_) async =>
                _buildOpenExecSession(stdout: '$windowLine\n${_doneMarker()}'),
          );

          // listWindows populates _windowSnapshotCache when results are non-empty.
          final windows = await service.listWindows(session, 'main');
          expect(windows, hasLength(1));
          expect(TmuxService.hasWindowSnapshotCacheEntry(62), isTrue);

          // After clearCache the snapshot is gone.
          await service.clearCache(62);
          expect(TmuxService.hasWindowSnapshotCacheEntry(62), isFalse);
        },
      );

      test(
        'clears exec-channel backoff so the next exec channel is not throttled',
        () async {
          final client = _MockSshClient();
          final session = _buildSession(client, connectionId: 63);
          const service = TmuxService();

          // Trigger a channel-open failure so a backoff entry is recorded.
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
            (_) async =>
                Future<SSHSession>.error(SSHChannelOpenError(2, 'open failed')),
          );
          await expectLater(
            service.listWindows(session, 'main'),
            throwsA(isA<SSHChannelOpenError>()),
          );
          expect(TmuxService.hasExecChannelBackoffEntry(63), isTrue);

          // clearCache must remove the backoff so the next open is attempted.
          await service.clearCache(63);
          expect(TmuxService.hasExecChannelBackoffEntry(63), isFalse);
        },
      );

      test(
        'clearCache for one connection does not affect another connection',
        () async {
          final clientA = _MockSshClient();
          final clientB = _MockSshClient();
          final sessionA = _buildSession(clientA, connectionId: 64);
          final sessionB = _buildSession(clientB, connectionId: 65);
          const service = TmuxService();

          for (final client in [clientA, clientB]) {
            when(() => client.execute(any(), pty: any(named: 'pty')))
                .thenAnswer(
                  (_) async => _buildOpenExecSession(
                    stdout: '/opt/homebrew/bin/codex\n${_doneMarker()}',
                  ),
                );
          }

          await service.detectInstalledAgentTools(sessionA);
          await service.detectInstalledAgentTools(sessionB);
          expect(TmuxService.hasInstalledAgentToolsCacheEntry(64), isTrue);
          expect(TmuxService.hasInstalledAgentToolsCacheEntry(65), isTrue);

          // Clearing A must not affect B.
          await service.clearCache(64);
          expect(TmuxService.hasInstalledAgentToolsCacheEntry(64), isFalse);
          expect(TmuxService.hasInstalledAgentToolsCacheEntry(65), isTrue);

          // Clean up B.
          await service.clearCache(65);
        },
      );

      test('matches control-mode %begin/%end by block id, keeps %-prefixed lines, and survives invalid UTF-8', () async {
        final client = _MockSshClient();
        final session = _buildSession(client, connectionId: 66);
        const service = TmuxService();
        final stdoutController = StreamController<Uint8List>();
        addTearDown(stdoutController.close);

        final written = <String>[];
        final controlExec = _buildInteractiveExecSession(
          stdoutController: stdoutController,
          onWrite: (cmd) {
            written.add(cmd.trim());
            if (cmd.contains('refresh-client -B')) {
              stdoutController.add(
                _utf8Bytes('%begin 1700 1 1\n%end 1700 1 1\n'),
              );
            } else if (cmd.contains('list-windows')) {
              // Emit invalid UTF-8 in a notification, then a command block
              // whose payload includes spoofed %end/%error lines and %0 text.
              stdoutController
                ..add(Uint8List.fromList([0xFF, 0xFE, 0x0A]))
                ..add(
                  _utf8Bytes(
                    '%begin 1700 2 1\n'
                    '${_tmuxWindowLine(id: '@1', panePid: 100, title: '%end 9999 99 1')}\n'
                    '%begin 9999 99 0\n'
                    '%begin 9999 99 1\n'
                    '%end 9999 99 1\n'
                    '%error 9999 99 1\n'
                    '%0 literal percent line\n'
                    '${_tmuxWindowLine(id: '@2', panePid: 200, title: '%begin 8888 88 0')}\n'
                    '%end 1700 2 1\n',
                  ),
                );
            }
          },
        );
        _stubExec(client, (command) {
          if (command.contains('-CC attach-session')) {
            return controlExec;
          }
          return _buildOpenExecSession(stdout: _doneMarker());
        });

        final sub = service.watchWindowChanges(session, 'main').listen((_) {});
        addTearDown(sub.cancel);
        await pumpEventQueue();

        final windows = await service.listWindows(session, 'main');
        expect(windows.map((w) => w.id).toList(), ['@1', '@2']);
        expect(windows.first.paneTitle, '%end 9999 99 1');
        expect(windows.last.paneTitle, '%begin 8888 88 0');

        await sub.cancel();
        await service.clearCache(66);
      });
    });
  });
}

SshSession _buildSession(SSHClient client, {int connectionId = 1}) {
  addTearDown(() => const TmuxService().clearCache(connectionId));
  return SshSession(
    connectionId: connectionId,
    hostId: 1,
    client: client,
    config: const SshConnectionConfig(
      hostname: 'example.com',
      port: 22,
      username: 'tester',
    ),
  );
}

String _tmuxWindowLine({
  required String id,
  required int panePid,
  String title = 'Title',
  int activity = 100,
}) => [
  '0',
  'copilot',
  '1',
  'copilot',
  '/tmp/project',
  '*',
  title,
  '$activity',
  'copilot',
  '',
  id,
  '$panePid',
].join(tmuxWindowFieldSeparator);

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Timed out waiting for condition');
}

bool _isCopilotMetadataCommand(String command) =>
    command.contains('ps -eo pid=,ppid=,comm=,args=');

class _MockSshClient extends Mock implements SSHClient {
  @override
  bool get isClosed => false;
}

class _MockExecSession extends Mock implements SSHSession {}

class _MockByteSink extends Mock implements StreamSink<Uint8List> {}

const _execDoneMarker = '__flutty_tmux_exec_done__';

String _doneMarker([int status = 0]) => '$_execDoneMarker:$status\n';

Stream<Uint8List> _openUtf8Stream(String value) =>
    Stream<Uint8List>.multi((controller) {
      if (value.isNotEmpty) {
        scheduleMicrotask(
          () => controller.add(Uint8List.fromList(utf8.encode(value))),
        );
      }
    });

Stream<Uint8List> _closedUtf8Stream(String value) =>
    Stream<Uint8List>.fromIterable(
      value.isEmpty ? const [] : [Uint8List.fromList(utf8.encode(value))],
    );

Uint8List _utf8Bytes(String value) => Uint8List.fromList(utf8.encode(value));

/// Splits a control-mode command line the way tmux does for the subset the
/// service writes: single quotes group, and `;` outside quotes is its own
/// token (a separator; `\;` stays a literal argument).
List<String> _tmuxControlArgs(String line) {
  final args = <String>[];
  final current = StringBuffer();
  var quoted = false;
  var inToken = false;
  void flush() {
    if (inToken) args.add(current.toString());
    current.clear();
    inToken = false;
  }

  for (final char in line.trimRight().split('')) {
    if (char == "'") {
      quoted = !quoted;
      inToken = true;
    } else if (!quoted && char == ' ') {
      flush();
    } else if (!quoted && char == ';' && !current.toString().endsWith(r'\')) {
      flush();
      args.add(';');
    } else {
      current.write(char);
      inToken = true;
    }
  }
  flush();
  return args;
}

void _ignoreInvocation(Invocation _) {}

SSHSession _buildOpenExecSession({
  String stdout = '',
  String stderr = '',
  Future<void>? done,
}) {
  final session = _MockExecSession();
  final doneFuture = done ?? Completer<void>().future;
  when(() => session.stdout).thenAnswer((_) => _openUtf8Stream(stdout));
  when(() => session.stderr).thenAnswer((_) => _openUtf8Stream(stderr));
  when(() => session.done).thenAnswer((_) => doneFuture);
  when(session.close).thenAnswer(_ignoreInvocation);
  return session;
}

SSHSession _buildClosedExecSession({String stdout = '', String stderr = ''}) {
  final session = _MockExecSession();
  when(() => session.stdout).thenAnswer((_) => _closedUtf8Stream(stdout));
  when(() => session.stderr).thenAnswer((_) => _closedUtf8Stream(stderr));
  when(() => session.done).thenAnswer((_) => Future<void>.value());
  when(session.close).thenAnswer(_ignoreInvocation);
  return session;
}

/// The block tmux 3.7c emits for the `attach-session` command itself before
/// answering any client command (captured from a real `tmux -CC attach`):
/// flags `0` marks it as not issued by this control client.
const _tmuxControlAttachBlock =
    '%begin 1791181519 283 0\n%end 1791181519 283 0\n';

SSHSession _buildInteractiveExecSession({
  required StreamController<Uint8List> stdoutController,
  void Function(String)? onWrite,
  String stderr = '',
  Future<void>? done,
  Future<void>? stdinClose,
}) {
  // Deliver the attach block as soon as the observer listens, like tmux does.
  stdoutController.add(_utf8Bytes(_tmuxControlAttachBlock));
  final session = _MockExecSession();
  final doneFuture = done ?? Completer<void>().future;
  final stdinSink = _MockByteSink();
  when(stdinSink.close).thenAnswer((_) => stdinClose ?? Future<void>.value());
  when(() => session.stdout).thenAnswer((_) => stdoutController.stream);
  when(() => session.stderr).thenAnswer((_) => _openUtf8Stream(stderr));
  when(() => session.done).thenAnswer((_) => doneFuture);
  when(() => session.stdin).thenAnswer((_) => stdinSink);
  when(session.close).thenAnswer(_ignoreInvocation);
  when(() => session.write(any())).thenAnswer((invocation) {
    final data = invocation.positionalArguments.single as List<int>;
    onWrite?.call(utf8.decode(data));
  });
  return session;
}

void _stubExec(
  SSHClient client,
  FutureOr<SSHSession> Function(String) response,
) {
  when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
    (call) async => response(call.positionalArguments.single as String),
  );
}

Queue<SSHSession> _queueExec(SSHClient client, List<SSHSession> responses) {
  final queue = Queue<SSHSession>.of(responses);
  _stubExec(client, (_) => queue.removeFirst());
  return queue;
}
