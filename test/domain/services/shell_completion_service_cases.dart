import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' as ssh;
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/shell_completion_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_screen_policy.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

class _MockByteSink extends Mock implements StreamSink<Uint8List> {}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

SshSession _buildShellCompletionSession(
  ssh.SSHClient client, {
  required int connectionId,
  required int hostId,
}) => SshSession(
  connectionId: connectionId,
  hostId: hostId,
  client: client,
  config: const SshConnectionConfig(
    hostname: 'example.com',
    port: 22,
    username: 'tester',
  ),
);

/// Completes [invocation] against a session whose only exec output is the
/// remote history listing [commands].
Future<List<ShellCompletionSuggestion>> _completeFromHistory(
  ShellCompletionInvocation invocation,
  List<String> commands,
) {
  final client = MockSshClient();
  _stubHistoryExec(client, commands);
  return ShellCompletionService().complete(
    _buildShellCompletionSession(client, connectionId: 1, hostId: 1),
    invocation,
  );
}

void _stubHistoryExec(ssh.SSHClient client, List<String> commands) {
  final exec = MockSessionWithChannel();
  final output = [
    '__FLUTTY_HISTORY_START__',
    ...commands.map((command) => 'bash\t$command'),
    '__FLUTTY_HISTORY_DONE__',
  ].join('\n');
  when(() => exec.stdout).thenAnswer(
    (_) => Stream<Uint8List>.fromIterable([
      Uint8List.fromList(utf8.encode(output)),
    ]),
  );
  when(() => exec.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(() => exec.done).thenAnswer((_) => Future<void>.value());
  when(() => client.execute(any(), pty: any(named: 'pty')))
      .thenAnswer((_) async => exec);
}

class _PendingHistoryExec {
  _PendingHistoryExec(ssh.SSHClient client) {
    when(() => exec.stdout).thenAnswer((_) => _stdout.stream);
    when(() => exec.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
    when(() => exec.done).thenAnswer((_) => _done.future);
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          if (!started.isCompleted) {
            started.complete();
          }
          return exec;
        });
  }

  final MockSessionWithChannel exec = MockSessionWithChannel();
  final StreamController<Uint8List> _stdout = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  final Completer<void> started = Completer<void>();

  Future<void> complete(List<String> commands) async {
    final output = [
      '__FLUTTY_HISTORY_START__',
      ...commands.map((command) => 'bash\t$command'),
      '__FLUTTY_HISTORY_DONE__',
    ].join('\n');
    _stdout.add(Uint8List.fromList(utf8.encode(output)));
    await _stdout.close();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }
}

/// Registers tests from shell_completion_service_test.dart.
void registerDomainServicesShellCompletionServiceTests() {
  group('shell_completion_service', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUpAll(() {
      registerFallbackValue(const ssh.SSHPtyConfig());
      registerFallbackValue(SshExecPriority.normal);
      registerFallbackValue(Uint8List(0));
    });
    tearDown(resetQueuedSshExecsForTesting);

    for (final history in [false, true]) {
      test(
        'stdout collector decodes split UTF-8 and truncates, history=$history',
        () async {
          const command = 'éclair';
          const historyOutput = '__FLUTTY_HISTORY_START__\nbash\t$command\n';
          const completionOutput = 'command\t$command\n';
          final retained = history ? historyOutput : completionOutput;
          final service = ShellCompletionService(
            maxHistoryOutputChars: history ? retained.length : 80000,
            maxOutputChars: history ? 12000 : retained.length,
          );
          final client = MockSshClient();
          final session = _buildShellCompletionSession(
            client,
            connectionId: 101,
            hostId: 101,
          );
          final execs = <ssh.SSHSession>[];
          var calls = 0;
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            _,
          ) async {
            final output = !history && calls++ == 0
                ? ''
                : '$retained${history ? 'bash' : 'command'}\téother\n';
            final exec = MockSessionWithChannel();
            execs.add(exec);
            when(() => exec.stdout).thenAnswer(
              (_) => Stream.fromIterable(
                utf8.encode(output).map((byte) => Uint8List.fromList([byte])),
              ),
            );
            when(() => exec.stderr)
                .thenAnswer((_) => Stream.value(Uint8List.fromList([1, 2, 3])));
            when(() => exec.done).thenAnswer((_) => Future<void>.value());
            return exec;
          });
          final invocation = _commandInvocation('é', '/repo');
          final suggestions = await service.complete(session, invocation);
          expect(suggestions.map((entry) => entry.label), [command]);
          for (final exec in execs) {
            verify(exec.close).called(1);
            verify(() => exec.stderr).called(1);
          }
        },
      );
    }

    test(
      'stdout collector closes completion and history channels on timeout',
      () async {
        final service = ShellCompletionService(
          timeout: const Duration(milliseconds: 10),
          historyTimeout: const Duration(milliseconds: 10),
          historyLoadTimeout: const Duration(milliseconds: 10),
        );
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 102,
          hostId: 102,
        );
        final execs = <ssh.SSHSession>[];
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final exec = MockSessionWithChannel();
              execs.add(exec);
              when(() => exec.stdout).thenAnswer((_) => const Stream.empty());
              when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
              when(() => exec.done).thenAnswer((_) => Completer<void>().future);
              return exec;
            });
        final invocation = _commandInvocation('xyz', '/repo');
        await expectLater(
          service.complete(session, invocation),
          throwsA(isA<TimeoutException>()),
        );
        expect(execs, hasLength(2));
        for (final exec in execs) {
          verify(exec.close).called(1);
        }
      },
    );

    test('history from a slow link is loaded once and nobody waits for it', () {
      fakeAsync((async) {
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 108,
          hostId: 108,
        );
        final history = _PendingHistoryExec(client);
        var loads = 0;
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          call,
        ) async {
          final command = call.positionalArguments.single as String;
          if (command.contains('__FLUTTY_HISTORY_START__')) {
            loads++;
            return history.exec;
          }
          final exec = MockSessionWithChannel();
          when(() => exec.stdout).thenAnswer(
            (_) =>
                Stream.value(Uint8List.fromList(utf8.encode('command\tgit'))),
          );
          when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
          when(() => exec.done).thenAnswer((_) => Future<void>.value());
          return exec;
        });
        final service = ShellCompletionService();
        List<String>? shown;
        void type(String text) {
          shown = null;
          final invocation = _commandInvocation(text, '/repo');
          service
            ..primeHistory(session, invocation)
            ..complete(session, invocation).then(
              (suggestions) => shown = [
                for (final suggestion in suggestions) suggestion.label,
              ],
            );
          async.elapse(const Duration(milliseconds: 800));
        }

        type('g');
        expect(shown, ['git']);
        type('gi');
        expect(shown, ['git']);
        unawaited(history.complete(['git status']));
        async.flushMicrotasks();
        type('git');
        expect(shown, contains('git status'));
        expect(loads, 1);
      });
    });

    test('opening the history channel is part of the time for the load', () {
      fakeAsync((async) {
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 109,
          hostId: 109,
        );
        final history = _PendingHistoryExec(client);
        final opening = Completer<ssh.SSHSession>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => opening.future);
        ShellCompletionService().primeHistory(
          session,
          _commandInvocation('g', '/repo'),
        );
        async.elapse(const Duration(seconds: 9));
        opening.complete(history.exec);
        async.flushMicrotasks();
        verifyNever(history.exec.close);
        async.elapse(const Duration(seconds: 1));
        verify(history.exec.close).called(1);
      });
    });

    for (final lateResult in ['never', 'channel', 'error']) {
      test(
        'history and completion opens time out with late $lateResult',
        () async {
          final service = ShellCompletionService(
            timeout: const Duration(milliseconds: 10),
            historyTimeout: const Duration(milliseconds: 10),
            historyLoadTimeout: const Duration(milliseconds: 10),
          );
          final client = MockSshClient();
          final session = _buildShellCompletionSession(
            client,
            connectionId: 104,
            hostId: 104,
          );
          final openings = <Completer<ssh.SSHSession>>[];
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) {
                final opening = Completer<ssh.SSHSession>();
                openings.add(opening);
                return opening.future;
              });
          final invocation = _commandInvocation('xyz', '/repo');
          // Repeating the exact request also proves neither in-flight entry sticks.
          for (var attempt = 0; attempt < 2; attempt++) {
            await expectLater(
              service.complete(session, invocation),
              throwsA(isA<TimeoutException>()),
            );
            expect(activeQueuedSshExecCountForTesting(104), 0);
            expect(pendingQueuedSshExecCountForTesting(104), 0);
          }
          expect(openings, hasLength(4));
          final channels = <ssh.SSHSession>[];
          for (final opening in openings) {
            if (lateResult == 'channel') {
              final channel = MockSessionWithChannel();
              channels.add(channel);
              opening.complete(channel);
            } else if (lateResult == 'error') {
              opening.completeError(StateError('late failure'));
            }
          }
          await pumpEventQueue();
          for (final channel in channels) {
            verify(channel.channel.destroy).called(1);
          }
        },
      );
    }

    for (final stdinCloseHangs in [false, true]) {
      test('interactive collector subscribes before writing and closes once '
          '(stdin close hangs: $stdinCloseHangs)', () async {
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 103,
          hostId: 103,
        );
        final exec = MockSessionWithChannel();
        final input = _MockByteSink();
        final output = StreamController<Uint8List>();
        final done = Completer<void>();
        when(() => exec.stdout).thenAnswer((_) => output.stream);
        when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
        when(() => exec.done).thenAnswer((_) => done.future);
        when(() => exec.stdin).thenReturn(input);
        when(() => exec.write(any())).thenAnswer((_) {
          expect(output.hasListener, isTrue);
          output.add(
            Uint8List.fromList(
              utf8.encode('argument\téclair\n__FLUTTY_ZSH_NATIVE_DONE__\n'),
            ),
          );
        });
        when(input.close).thenAnswer((_) async {
          await output.close();
          done.complete();
          if (stdinCloseHangs) await Completer<void>().future;
        });
        final history = MockSessionWithChannel();
        when(() => history.stdout).thenAnswer((_) => const Stream.empty());
        when(() => history.stderr).thenAnswer((_) => const Stream.empty());
        when(() => history.done).thenAnswer((_) => Future<void>.value());
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (invocation) async =>
              invocation.namedArguments[#pty] == null ? history : exec,
        );
        const invocation = ShellCompletionInvocation(
          commandLine: 'tool é',
          cursorOffset: 6,
          token: 'é',
          tokenStart: 5,
          mode: ShellCompletionMode.argument,
          commandName: 'tool',
          shellCommand: 'zsh',
          words: ['tool', 'é'],
          wordIndex: 1,
          workingDirectory: '/repo',
        );
        final service = ShellCompletionService(
          interactiveZshTimeout: const Duration(milliseconds: 10),
        );
        final results = await Future.wait([
          service.complete(session, invocation),
          service.complete(session, invocation),
        ]).timeout(const Duration(seconds: 1));
        for (final suggestions in results) {
          if (stdinCloseHangs) {
            expect(suggestions, isEmpty);
          } else {
            expect(suggestions.single.label, 'tool éclair');
          }
        }
        verify(input.close).called(1);
        verify(exec.close).called(1);
      });
    }

    group('interactive zsh probe', () {
      ShellCompletionInvocation argument(String token, {String? shell}) =>
          ShellCompletionInvocation(
            commandLine: 'cat $token',
            cursorOffset: 4 + token.length,
            token: token,
            tokenStart: 4,
            mode: ShellCompletionMode.argument,
            commandName: 'cat',
            shellCommand: shell,
            words: ['cat', token],
            wordIndex: 1,
            workingDirectory: '/repo',
          );

      Future<int> countProbes(
        List<ShellCompletionInvocation> invocations,
      ) async {
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 105,
          hostId: 105,
        );
        var probes = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              final isProbe = call.namedArguments[#pty] != null;
              if (isProbe) probes++;
              final exec = MockSessionWithChannel();
              when(() => exec.stdout).thenAnswer((_) => const Stream.empty());
              when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
              when(() => exec.done).thenAnswer((_) => Future<void>.value());
              final input = _MockByteSink();
              when(input.close).thenAnswer((_) async {});
              when(() => exec.stdin).thenReturn(input);
              when(() => exec.exitCode).thenReturn(isProbe ? 78 : 0);
              return exec;
            });
        final service = ShellCompletionService();
        for (final invocation in invocations) {
          await service.complete(session, invocation);
        }
        return probes;
      }

      // A PTY zsh still at its prompt ignores EOF, so a probe that times out
      // kept its channel, and the sshd session behind it, for the life of the
      // connection, until the server's MaxSessions refused SFTP.
      test('that never finishes has its channel destroyed', () {
        fakeAsync((async) {
          final client = MockSshClient();
          final session = _buildShellCompletionSession(
            client,
            connectionId: 106,
            hostId: 106,
          );
          final probe = MockSessionWithChannel();
          final input = _MockByteSink();
          when(() => probe.stdout)
              .thenAnswer((_) => StreamController<Uint8List>().stream);
          when(() => probe.stderr).thenAnswer((_) => const Stream.empty());
          when(() => probe.done).thenAnswer((_) => Completer<void>().future);
          when(() => probe.stdin).thenReturn(input);
          when(() => probe.write(any())).thenAnswer((_) {});
          when(input.close).thenAnswer((_) async {});
          final fallback = MockSessionWithChannel();
          when(() => fallback.stdout).thenAnswer((_) => const Stream.empty());
          when(() => fallback.stderr).thenAnswer((_) => const Stream.empty());
          when(() => fallback.done).thenAnswer((_) => Future<void>.value());
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
            (call) async =>
                call.namedArguments[#pty] == null ? fallback : probe,
          );
          final service = ShellCompletionService(
            interactiveZshTimeout: const Duration(milliseconds: 10),
          );

          unawaited(service.complete(session, argument('a')));
          async.elapse(const Duration(milliseconds: 500));
          verify(probe.close).called(1);
          verifyNever(probe.channel.destroy);

          async.elapse(abandonedSshExecCloseGrace);
          verify(probe.channel.destroy).called(1);
        });
      });

      test('is skipped when the invocation names a non-zsh shell', () async {
        expect(
          await countProbes([
            argument('a', shell: '/bin/bash'),
            argument('b', shell: 'fish'),
          ]),
          0,
        );
      });

      test(
        'runs once per connection and shell after reporting unsupported',
        () async {
          expect(
            await countProbes([
              argument('a'),
              argument('ab'),
              // A newly detected shell is probed again.
              argument('abc', shell: '-zsh'),
              argument('abcd', shell: '-zsh'),
            ]),
            2,
          );
        },
      );
    });

    group('buildShellCompletionInvocation', () {
      test('uses a captured prompt prefix to isolate the command text', () {
        const prompt = 'depoll@mac-mini ~ % ';
        final invocation = buildShellCompletionInvocation(
          terminalText: '${prompt}gi',
          terminalCursorOffset: '${prompt}gi'.length,
          promptPrefix: prompt,
          workingDirectory: '/Users/depoll',
        );

        expect(invocation, isNotNull);
        expect(invocation!.commandLine, 'gi');
        expect(invocation.cursorOffset, 2);
        expect(invocation.token, 'gi');
        expect(invocation.tokenStart, 0);
        expect(invocation.mode, ShellCompletionMode.command);
        expect(invocation.workingDirectory, '/Users/depoll');
      });

      test('falls back to common shell prompt markers', () {
        final invocation = buildShellCompletionInvocation(
          terminalText: r'tester@host ~/project $ git',
          terminalCursorOffset: r'tester@host ~/project $ git'.length,
        );

        expect(invocation, isNotNull);
        expect(invocation!.commandLine, 'git');
        expect(invocation.mode, ShellCompletionMode.command);
      });

      test('recovers from a prompt prefix that captured command text', () {
        final invocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~/project % git ch',
          terminalCursorOffset: 'tester@host ~/project % git ch'.length,
          promptPrefix: 'tester@host ~/project % git ',
        );

        expect(invocation, isNotNull);
        expect(invocation!.commandLine, 'git ch');
        expect(invocation.commandName, 'git');
        expect(invocation.token, 'ch');
        expect(invocation.tokenStart, 4);
        expect(invocation.mode, ShellCompletionMode.argument);
      });

      test('resolves cd arguments as directory completions', () {
        final invocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~ % cd Ser',
          terminalCursorOffset: 'tester@host ~ % cd Ser'.length,
        );

        expect(invocation, isNotNull);
        expect(invocation!.commandLine, 'cd Ser');
        expect(invocation.commandName, 'cd');
        expect(invocation.token, 'Ser');
        expect(invocation.tokenStart, 3);
        expect(invocation.mode, ShellCompletionMode.directory);
      });

      test('does not request all commands at an empty prompt', () {
        final invocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~ % ',
          terminalCursorOffset: 'tester@host ~ % '.length,
        );

        expect(invocation, isNull);
      });

      test('allows empty argument tokens for history-only completions', () {
        final argumentInvocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~ % git ',
          terminalCursorOffset: 'tester@host ~ % git '.length,
        );

        expect(argumentInvocation, isNotNull);
        expect(argumentInvocation!.commandLine, 'git ');
        expect(argumentInvocation.commandName, 'git');
        expect(argumentInvocation.token, isEmpty);
        expect(argumentInvocation.tokenStart, 4);
        expect(argumentInvocation.mode, ShellCompletionMode.argument);
      });

      test('requests shell-native argument completions for typed tokens', () {
        final argumentInvocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~ % git c',
          terminalCursorOffset: 'tester@host ~ % git c'.length,
          shellCommand: 'zsh',
        );

        expect(argumentInvocation, isNotNull);
        expect(argumentInvocation!.commandLine, 'git c');
        expect(argumentInvocation.commandName, 'git');
        expect(argumentInvocation.shellCommand, 'zsh');
        expect(argumentInvocation.token, 'c');
        expect(argumentInvocation.tokenStart, 4);
        expect(argumentInvocation.mode, ShellCompletionMode.argument);
        expect(argumentInvocation.words, ['git', 'c']);
        expect(argumentInvocation.wordIndex, 1);
      });

      test('allows empty directory tokens for history-only completions', () {
        final directoryInvocation = buildShellCompletionInvocation(
          terminalText: 'tester@host ~ % cd ',
          terminalCursorOffset: 'tester@host ~ % cd '.length,
        );

        expect(directoryInvocation, isNotNull);
        expect(directoryInvocation!.commandLine, 'cd ');
        expect(directoryInvocation.commandName, 'cd');
        expect(directoryInvocation.token, isEmpty);
        expect(directoryInvocation.tokenStart, 3);
        expect(directoryInvocation.mode, ShellCompletionMode.directory);
      });

      test(
        'allows known fallback subcommands after an empty argument token',
        () {
          final invocation = buildShellCompletionInvocation(
            terminalText: 'tester@host ~ % tmux ',
            terminalCursorOffset: 'tester@host ~ % tmux '.length,
          );

          expect(invocation, isNotNull);
          expect(invocation!.commandLine, 'tmux ');
          expect(invocation.commandName, 'tmux');
          expect(invocation.token, isEmpty);
          expect(invocation.tokenStart, 5);
          expect(invocation.mode, ShellCompletionMode.argument);
          expect(invocation.words, ['tmux']);
          expect(invocation.wordIndex, 1);
        },
      );

      test('keeps Windows backslashes as path separators', () {
        const prompt = r'PS C:\Users> ';
        ShellCompletionInvocation? build(
          String command, {
          bool windows = true,
        }) => buildShellCompletionInvocation(
          terminalText: '$prompt$command',
          terminalCursorOffset: '$prompt$command'.length,
          promptPrefix: prompt,
          windows: windows,
        );

        final invocation = build(r'cd C:\Users\de')!;
        expect(invocation.token, r'C:\Users\de');
        expect(invocation.tokenStart, 3);
        expect(invocation.mode, ShellCompletionMode.directory);
        expect(invocation.windows, isTrue);
        expect(build(r'cd C:\')?.token, r'C:\');
        // POSIX shells still treat the backslash as an escape.
        expect(build(r'cd C:\Users\de', windows: false)?.token, 'C:Usersde');
        expect(build(r'cd C:\', windows: false), isNull);

        final suggestion = parseShellCompletionOutput(
          'shell\tpowershell\ndirectory\tC:\\Users\\demo\n',
          invocation,
          windows: true,
        ).single;
        expect(suggestion.replacement, r'C:\Users\demo/');
        expect(suggestion.replacementStart, 3);
        expect(
          shouldAcceptShellCompletionSuggestion(
            originalInvocation: invocation,
            currentInvocation: invocation,
            suggestion: suggestion,
          ),
          isTrue,
        );
      });

      test('Windows path fallback splits on either separator', () {
        final script = buildWindowsShellCompletionScript(
          const ShellCompletionInvocation(
            commandLine: r'cd C:\Users\de',
            cursorOffset: 14,
            token: r'C:\Users\de',
            tokenStart: 3,
            mode: ShellCompletionMode.directory,
            commandName: 'cd',
            workingDirectory: null,
            windows: true,
          ),
        );
        expect(script, contains(r"$__flToken='C:\Users\de'"));
        expect(
          script,
          contains(r"$__flPrefix=($__flToken -replace '[^/\\]*$','')"),
        );
        expect(
          script,
          contains(r"$__flBase=($__flToken -replace '.*[/\\]','')"),
        );
      });
    });

    group('Windows completion quoting', () {
      const invocation = ShellCompletionInvocation(
        commandLine: 'Get-Content rep',
        cursorOffset: 15,
        token: 'rep',
        tokenStart: 12,
        mode: ShellCompletionMode.argument,
        commandName: 'Get-Content',
        words: ['Get-Content', 'rep'],
        wordIndex: 1,
        workingDirectory: null,
        windows: true,
      );

      List<String> replacements(String output) => parseShellCompletionOutput(
        output,
        invocation,
        windows: true,
      ).map((suggestion) => suggestion.replacement).toList();

      test('PowerShell literals are single-quoted, cmd.exe double-quoted', () {
        expect(
          replacements(
            'shell\tpowershell\nfile\treport\$draft.txt\n'
            "file\treport \$(calc) it's.txt\nfile\treport.txt\n",
          ),
          [r"'report $(calc) it''s.txt'", r"'report$draft.txt'", 'report.txt'],
        );
        expect(
          replacements(
            'shell\tcmd\nfile\treport\$draft.txt\nfile\tmy report.txt\n',
          ),
          ['"my report.txt"', r'report$draft.txt'],
        );
        expect(
          escapePowerShellCompletionToken('\u2019quote'),
          "'\u2019\u2019quote'",
        );
      });

      test('keeps TabExpansion2 insertion text verbatim', () {
        expect(
          replacements(
            'shell\tpwsh\n'
            'argument\t\$env:PATH\t\$env:PATH\n'
            "file\t./report\$draft.txt\t'.\\report\$draft.txt'\n",
          ),
          [r'$env:PATH', r"'.\report$draft.txt'"],
        );
      });

      test('the helper reports its resolved shell first', () {
        final script = buildWindowsShellCompletionScript(invocation);
        final shellLine = script.indexOf(
          r"[void]$__flOut.Append('shell');[void]$__flOut.Append([char]9);"
          r'[void]$__flOut.Append($__flShell)',
        );
        expect(
          shellLine,
          greaterThan(script.indexOf(r'$__flShell=__flResolveShellName')),
        );
        expect(script, contains(r'__flEmit $__flKind $__flText $__flNative'));
      });
    });

    group('buildShellCompletionStaticSuggestions', () {
      test('builds tmux subcommand suggestions for an empty token', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'tmux ',
          cursorOffset: 5,
          token: '',
          tokenStart: 5,
          mode: ShellCompletionMode.argument,
          commandName: 'tmux',
          words: ['tmux'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll',
        );

        final suggestions = buildShellCompletionStaticSuggestions(invocation);

        expect(suggestions, isNotNull);
        expect(suggestions!.take(4).map((suggestion) => suggestion.label), [
          'tmux attach',
          'tmux attach-session',
          'tmux new',
          'tmux new-session',
        ]);
        expect(suggestions.first.replacement, 'attach');
        expect(suggestions.first.replacementStart, 5);
        expect(suggestions.first.commitSuffix, ' ');
      });

      test('filters tmux subcommand suggestions as the token narrows', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'tmux a',
          cursorOffset: 6,
          token: 'a',
          tokenStart: 5,
          mode: ShellCompletionMode.argument,
          commandName: 'tmux',
          words: ['tmux', 'a'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll',
        );

        final suggestions = buildShellCompletionStaticSuggestions(invocation);

        expect(suggestions!.map((suggestion) => suggestion.label), [
          'tmux attach',
          'tmux attach-session',
        ]);
      });

      test('returns null for commands without a static provider', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'git a',
          cursorOffset: 5,
          token: 'a',
          tokenStart: 4,
          mode: ShellCompletionMode.argument,
          commandName: 'git',
          words: ['git', 'a'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll',
        );

        expect(buildShellCompletionStaticSuggestions(invocation), isNull);
      });
    });

    group('parseShellCompletionOutput', () {
      test('builds command and cd shortcut suggestions', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'c',
          cursorOffset: 1,
          token: 'c',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          workingDirectory: '/Users/depoll',
        );

        final suggestions = parseShellCompletionOutput(
          [
            'command\tcat',
            'command\tcd',
            'cd_directory\tServices',
            'cd_directory\t..',
          ].join('\n'),
          invocation,
        );

        expect(suggestions.map((suggestion) => suggestion.label), [
          'cd',
          'cd ..',
          'cd Services/',
          'cat',
        ]);
        expect(suggestions.first.replacement, 'cd');
        expect(suggestions.first.commitSuffix, ' ');
        expect(suggestions[2].replacement, 'cd Services/');
        expect(suggestions[2].replacementStart, 0);
      });

      test('escapes spaces in path replacements', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'cd Pro',
          cursorOffset: 6,
          token: 'Pro',
          tokenStart: 3,
          mode: ShellCompletionMode.directory,
          commandName: 'cd',
          workingDirectory: '/Users/depoll',
        );

        final suggestions = parseShellCompletionOutput(
          'directory\tProject Files',
          invocation,
        );

        expect(suggestions.single.label, 'cd Project Files/');
        expect(suggestions.single.replacement, r'Project\ Files/');
        expect(suggestions.single.replacementStart, 3);
        expect(suggestions.single.replacementEnd, 6);
      });

      test('labels dynamic argument suggestions with the command context', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'tmux a',
          cursorOffset: 6,
          token: 'a',
          tokenStart: 5,
          mode: ShellCompletionMode.argument,
          commandName: 'tmux',
          words: ['tmux', 'a'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll',
        );

        final suggestions = parseShellCompletionOutput(
          'argument\tattach',
          invocation,
        );

        expect(suggestions.single.label, 'tmux attach');
        expect(suggestions.single.replacement, 'attach');
        expect(suggestions.single.replacementStart, 5);
        expect(suggestions.single.commitSuffix, ' ');
      });
    });

    group('shell history suggestions', () {
      test('parseShellHistoryOutput reads bash, zsh, and fish commands', () {
        final commands = parseShellHistoryOutput(
          [
            '__FLUTTY_HISTORY_START__',
            'bash\tgit status',
            'zsh\t: 1777870000:0;git checkout feature/login',
            r'fish	- cmd: git commit\n--amend',
            '__FLUTTY_HISTORY_DONE__',
          ].join('\n'),
        );

        expect(commands, [
          'git status',
          'git checkout feature/login',
          'git commit --amend',
        ]);
      });

      test('normalizes history entries into trimmed command patterns', () {
        expect(
          normalizeShellHistoryCommandPattern('git commit -m "do something"'),
          'git commit -m',
        );
        expect(
          normalizeShellHistoryCommandPattern(
            'codex --prompt="do something" --sandbox workspace-write',
          ),
          'codex --prompt --sandbox',
        );
        expect(
          normalizeShellHistoryCommandPattern(
            'grep -f patterns.txt --exclude "*.dart" lib',
          ),
          'grep -f --exclude lib',
        );
        expect(
          normalizeShellHistoryCommandPattern(
            ': 1777870000:0;git checkout feature/login',
          ),
          'git checkout feature/login',
        );
        expect(
          normalizeShellHistoryCommandPattern(
            'tmux%20new-session%20-A%20-s%20monkeyssh',
          ),
          isNull,
        );
      });

      test(
        'history suggestions rank by token count frequency and recency',
        () async {
          const invocation = ShellCompletionInvocation(
            commandLine: 'git c',
            cursorOffset: 5,
            token: 'c',
            tokenStart: 4,
            mode: ShellCompletionMode.argument,
            commandName: 'git',
            words: ['git', 'c'],
            wordIndex: 1,
            workingDirectory: '/Users/depoll/project',
          );

          final suggestions = await _completeFromHistory(invocation, [
            'git commit',
            'git checkout feature/login',
            'git commit -m "old message"',
            'git cherry-pick abc',
            'git clean -fd',
            'git commit -m "new message"',
            'git cherry-pick abc',
            'git commit -m "new message"',
          ]);

          expect(suggestions.map((suggestion) => suggestion.label), [
            'commit',
            'cherry-pick',
            'clean',
            'checkout',
            'git commit',
            'git cherry-pick abc',
            'git clean -fd',
            'git checkout feature/login',
            'git commit -m "new message"',
            'git commit -m "old message"',
          ]);
          expect(suggestions.first.kind, ShellCompletionSuggestionKind.history);
          expect(suggestions.first.replacementStart, 4);
          expect(suggestions.first.replacementEnd, 5);
          expect(suggestions.first.replacement, 'commit');
          expect(suggestions.first.commitSuffix, ' ');
          expect(suggestions[4].replacementStart, 0);
          expect(suggestions[4].replacementEnd, 5);
          expect(suggestions[4].replacement, 'git commit');
        },
      );

      test('history suggestions filter encoded command names', () async {
        final invocation = _commandInvocation('tmu', '/Users/depoll/project');

        final suggestions = await _completeFromHistory(invocation, [
          'tmux%20new-session%20-A%20-s%20monkeyssh',
          'tmux new-session -A -s monkeyssh',
          'tmux',
          'tmux',
        ]);

        expect(suggestions.map((suggestion) => suggestion.label), [
          'tmux',
          'tmux new-session -A -s monkeyssh',
        ]);
      });

      test(
        'service reuses host-cached history while fresh connection loads',
        () async {
          final service = ShellCompletionService();
          final firstClient = MockSshClient();
          final secondClient = MockSshClient();
          final firstSession = _buildShellCompletionSession(
            firstClient,
            connectionId: 1,
            hostId: 42,
          );
          final secondSession = _buildShellCompletionSession(
            secondClient,
            connectionId: 2,
            hostId: 42,
          );
          const invocation = ShellCompletionInvocation(
            commandLine: 'git c',
            cursorOffset: 5,
            token: 'c',
            tokenStart: 4,
            mode: ShellCompletionMode.argument,
            commandName: 'git',
            words: ['git', 'c'],
            wordIndex: 1,
            workingDirectory: '/Users/depoll/project',
          );

          _stubHistoryExec(firstClient, ['git commit']);
          await service.complete(firstSession, invocation);

          final cachedSuggestions = service.cachedHistorySuggestions(
            secondSession,
            invocation,
          );
          expect(cachedSuggestions.map((suggestion) => suggestion.label), [
            'commit',
            'git commit',
          ]);

          _stubHistoryExec(secondClient, ['git checkout feature/login']);
          final freshSuggestions = await service.complete(
            secondSession,
            invocation,
          );

          expect(freshSuggestions.map((suggestion) => suggestion.label), [
            'checkout',
            'git checkout feature/login',
          ]);
          verify(() => secondClient.execute(any(), pty: any(named: 'pty')))
              .called(1);
        },
      );

      test(
        'runs PowerShell completion and history probes on Windows remotes',
        () async {
          final service = ShellCompletionService();
          final client = MockSshClient();
          final session = _buildShellCompletionSession(
            client,
            connectionId: 7,
            hostId: 99,
          );
          when(() => client.remoteVersion)
              .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.first as String;
                final script = decodeEncodedPowerShell(command);
                final output = script.contains('ConsoleHost_history')
                    ? '__FLUTTY_HISTORY_START__\n__FLUTTY_HISTORY_DONE__\n'
                    : 'command\tgit\ncommand\tgitk\n';
                final exec = MockSessionWithChannel();
                when(() => exec.stdout).thenAnswer(
                  (_) => Stream<Uint8List>.fromIterable([
                    Uint8List.fromList(utf8.encode(output)),
                  ]),
                );
                when(() => exec.stderr)
                    .thenAnswer((_) => const Stream<Uint8List>.empty());
                when(() => exec.done).thenAnswer((_) => Future<void>.value());
                when(exec.close).thenAnswer((_) {});
                return exec;
              });
          const invocation = ShellCompletionInvocation(
            commandLine: 'gi',
            cursorOffset: 2,
            token: 'gi',
            tokenStart: 0,
            mode: ShellCompletionMode.command,
            workingDirectory: r'C:\Users\tester',
          );

          final suggestions = await service.complete(session, invocation);

          expect(suggestions, isNotEmpty);
          expect(
            suggestions.any((suggestion) => suggestion.label == 'git'),
            true,
          );
          final commands = verify(
            () => client.execute(captureAny(), pty: any(named: 'pty')),
          ).captured.cast<String>();
          expect(
            commands.every((command) => command.contains('-EncodedCommand ')),
            isTrue,
          );
        },
      );

      test('uses TabExpansion2 for Windows argument completions', () async {
        final service = ShellCompletionService();
        final client = MockSshClient();
        final session = _buildShellCompletionSession(
          client,
          connectionId: 8,
          hostId: 100,
        );
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.first as String;
              final script = decodeEncodedPowerShell(command);
              final output = script.contains('HistorySavePath')
                  ? '__FLUTTY_HISTORY_START__\n__FLUTTY_HISTORY_DONE__\n'
                  : 'argument\tcheckout\nargument\tcherry-pick\n';
              final exec = MockSessionWithChannel();
              when(() => exec.stdout).thenAnswer(
                (_) => Stream<Uint8List>.fromIterable([
                  Uint8List.fromList(utf8.encode(output)),
                ]),
              );
              when(() => exec.stderr)
                  .thenAnswer((_) => const Stream<Uint8List>.empty());
              when(() => exec.done).thenAnswer((_) => Future<void>.value());
              when(exec.close).thenAnswer((_) {});
              return exec;
            });
        const invocation = ShellCompletionInvocation(
          commandLine: 'git ch',
          cursorOffset: 6,
          token: 'ch',
          tokenStart: 4,
          mode: ShellCompletionMode.argument,
          commandName: 'git',
          shellCommand: 'powershell.exe',
          words: ['git', 'ch'],
          wordIndex: 1,
          workingDirectory: r'C:\Users\tester',
        );

        final suggestions = await service.complete(session, invocation);

        expect(suggestions.map((suggestion) => suggestion.label), [
          'git checkout',
          'git cherry-pick',
        ]);
        expect(suggestions.first.replacement, 'checkout');
        final commands = verify(
          () => client.execute(captureAny(), pty: any(named: 'pty')),
        ).captured.cast<String>();
        final completionScript = commands
            .map(decodeEncodedPowerShell)
            .singleWhere((script) => script.contains('TabExpansion2'));
        expect(completionScript, contains(r"$__flShell='powershell'"));
        expect(completionScript, contains(r'TabExpansion2 $__flCommandLine'));
      });

      test(
        'service keeps in-flight history loads scoped to their connection',
        () async {
          final service = ShellCompletionService();
          final firstClient = MockSshClient();
          final secondClient = MockSshClient();
          final firstSession = _buildShellCompletionSession(
            firstClient,
            connectionId: 1,
            hostId: 42,
          );
          final secondSession = _buildShellCompletionSession(
            secondClient,
            connectionId: 2,
            hostId: 42,
          );
          const invocation = ShellCompletionInvocation(
            commandLine: 'git c',
            cursorOffset: 5,
            token: 'c',
            tokenStart: 4,
            mode: ShellCompletionMode.argument,
            commandName: 'git',
            words: ['git', 'c'],
            wordIndex: 1,
            workingDirectory: '/Users/depoll/project',
          );

          final pendingExec = _PendingHistoryExec(firstClient);
          final firstFuture = service.complete(firstSession, invocation);
          await pendingExec.started.future;

          _stubHistoryExec(secondClient, ['git checkout feature/login']);
          final secondSuggestions = await service.complete(
            secondSession,
            invocation,
          );

          expect(secondSuggestions.map((suggestion) => suggestion.label), [
            'checkout',
            'git checkout feature/login',
          ]);
          verify(() => secondClient.execute(any(), pty: any(named: 'pty')))
              .called(1);

          await pendingExec.complete(['git commit']);
          final firstSuggestions = await firstFuture;
          expect(firstSuggestions.map((suggestion) => suggestion.label), [
            'commit',
            'git commit',
          ]);
        },
      );

      test('history suggestions match patterns around arguments', () async {
        const commandLine = 'codex --prompt "try history" --s';
        const invocation = ShellCompletionInvocation(
          commandLine: commandLine,
          cursorOffset: commandLine.length,
          token: '--s',
          tokenStart: 29,
          mode: ShellCompletionMode.argument,
          commandName: 'codex',
          words: ['codex', '--prompt', '"try history"', '--s'],
          wordIndex: 3,
          workingDirectory: '/Users/depoll/project',
        );

        final suggestions = await _completeFromHistory(invocation, [
          'codex --prompt="do something" --sandbox workspace-write',
        ]);

        expect(suggestions.map((suggestion) => suggestion.label), [
          '--sandbox',
        ]);
        expect(suggestions.single.replacementStart, 29);
        expect(suggestions.single.replacement, '--sandbox');
      });

      test('history remote command reads the preferred shell history file', () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'git c',
          cursorOffset: 5,
          token: 'c',
          tokenStart: 4,
          mode: ShellCompletionMode.argument,
          commandName: 'git',
          shellCommand: '/bin/zsh',
          words: ['git', 'c'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll/project',
        );

        final command = buildShellHistoryRemoteCommand(invocation);

        expect(command, contains("FLUTTY_PREFERRED_SHELL='/bin/zsh'"));
        expect(command, contains(r'tail -n 1200 "$flutty_path"'));
        expect(command, contains(r'${HISTFILE:-$HOME/.zsh_history}'));
        expect(command, contains('__FLUTTY_HISTORY_DONE__'));
        // One write for each line costs an SSH packet for each line.
        expect(command, isNot(contains('read -r')));
      });

      test(
        'history remote command prints the newest commands as they are',
        () async {
          final home = await Directory.systemTemp.createTemp('history-test-');
          addTearDown(() => home.delete(recursive: true));
          Future<List<String>> load(List<int> history) async {
            await File('${home.path}/.bash_history').writeAsBytes(history);
            final result = await Process.run(
              'sh',
              [
                '-c',
                buildShellHistoryRemoteCommand(_commandInvocation('g', '')),
              ],
              environment: {
                'HOME': home.path,
                'SHELL': '/bin/bash',
                'HISTFILE': '',
              },
              stdoutEncoding: const Utf8Codec(allowMalformed: true),
            );
            final output = result.stdout as String;
            // The app reads no more than this.
            expect(output.length, lessThan(80000));
            expect(output, endsWith('\n__FLUTTY_HISTORY_DONE__\n'));
            return parseShellHistoryOutput(output);
          }

          const commands = [
            r'printf "%s\n" a\\b',
            'echo "é"  &',
            "sed 's/a/b/'",
          ];
          // The last line has no end yet, and another is not valid UTF-8.
          expect(
            await load([
              ...latin1.encode('echo \xff\n'),
              ...utf8.encode(commands.join('\n')),
            ]),
            ['echo \ufffd', ...commands],
          );
          // The byte limit cuts a command at a different place for each length.
          for (final length in [100, 101, 102]) {
            final many = [
              for (var i = 0; i < 1500; i++) 'echo $i ${'x' * length}',
            ];
            final loaded = await load(utf8.encode('${many.join('\n')}\n'));
            expect(loaded, many.sublist(many.length - loaded.length));
            expect(loaded.length, greaterThan(600));
          }
        },
        skip: Platform.isWindows,
      );
    });

    test('escapeShellCompletionToken escapes shell metacharacters', () {
      expect(
        escapeShellCompletionToken('Project Files/(draft)'),
        r'Project\ Files/\(draft\)',
      );
    });

    test('escapeShellCompletionToken keeps surrogate pairs intact', () {
      final escaped = escapeShellCompletionToken('\u{1F600} notes.txt');
      expect(escaped, '\\\u{1F600}\\ notes.txt');
      expect(utf8.decode(utf8.encode(escaped)), escaped);
    });

    test('remote command sources startup files through the user shell', () {
      const invocation = ShellCompletionInvocation(
        commandLine: 'gi',
        cursorOffset: 2,
        token: 'gi',
        tokenStart: 0,
        mode: ShellCompletionMode.command,
        shellCommand: '/bin/zsh',
        workingDirectory: '/Users/depoll/project',
      );

      final command = buildShellCompletionRemoteCommand(invocation);

      expect(
        command,
        contains(r'flutty_shell=${FLUTTY_PREFERRED_SHELL:-${SHELL:-}}'),
      );
      expect(
        command,
        contains("export FLUTTY_MODE='command' FLUTTY_TOKEN='gi'"),
      );
      expect(command, contains("FLUTTY_COMMAND_LINE='gi'"));
      expect(command, contains('FLUTTY_CURSOR_OFFSET=2'));
      expect(command, contains('FLUTTY_WORD_INDEX=0'));
      expect(command, contains('FLUTTY_COMP_WORDS_ASSIGNMENT='));
      expect(command, contains("FLUTTY_PREFERRED_SHELL='/bin/zsh'"));
      expect(command, contains('FLUTTY_INCLUDE_CD_SHORTCUTS=0'));
      expect(command, contains("FLUTTY_CWD='/Users/depoll/project'"));
      expect(command, contains('FLUTTY_LIMIT=96'));
      expect(command, contains(r'FLUTTY_PROFILE_KIND=$flutty_profile_kind'));
      expect(command, contains(r'source_if_readable "$HOME/.zprofile"'));
      expect(command, contains(r'source_if_readable "$HOME/.zshrc"'));
      expect(command, contains('source_if_readable /etc/bash_completion'));
      expect(command, contains(r'eval "$FLUTTY_COMP_WORDS_ASSIGNMENT"'));
      expect(command, contains(r'_completion_loader "$cmd"'));
      expect(command, contains('emit_dynamic_argument_matches'));
      expect(command, isNot(contains('zpty -b')));
      expect(command, contains(r'''printf '%s\n' "$item"'''));
      expect(command, contains(r'source_if_readable "$HOME/.bash_profile"'));
      expect(command, contains(r'emit_line command "$item" || break'));
      expect(command, contains("FLUTTY_CWD='/Users/depoll/project'"));
    });

    test(
      'interactive zsh command drives zle completions through the active shell',
      () {
        const invocation = ShellCompletionInvocation(
          commandLine: 'git c',
          cursorOffset: 5,
          token: 'c',
          tokenStart: 4,
          mode: ShellCompletionMode.argument,
          commandName: 'git',
          shellCommand: 'zsh',
          words: ['git', 'c'],
          wordIndex: 1,
          workingDirectory: '/Users/depoll/project',
        );

        final command = buildInteractiveZshCompletionRemoteCommand(invocation);
        final input = buildInteractiveZshCompletionInput(invocation);

        expect(command, contains("FLUTTY_PREFERRED_SHELL='zsh'"));
        expect(
          command,
          contains(r'flutty_shell=${FLUTTY_PREFERRED_SHELL:-${SHELL:-}}'),
        );
        expect(command, contains('stty -echo'));
        expect(command, contains("FLUTTY_MODE='argument'"));
        expect(command, contains('flutty-zsh-completion.'));
        expect(command, contains(r'source_if_readable "$HOME/.zshrc"'));
        expect(command, contains('zle -C _flutty_complete'));
        expect(command, contains('bindkey "^I" _flutty_complete'));
        expect(command, contains(r'exec "$flutty_runner" -fi'));
        expect(input, contains(r'source "$FLUTTY_ZSH_COMPLETION_SETUP"'));
        expect(input, contains('git c\t'));
        expect(command, contains('__FLUTTY_ZSH_NATIVE_DONE__'));
        expect(
          command,
          contains(r'''printf 'zsh_argument\t%s\t%s%s%s\t%s\n' '''),
        );
      },
    );

    // Runs the probe the way sshd does, in a PTY, against the local zsh. Its
    // compadd wrapper once assigned zsh's read-only `status`, which aborted the
    // widget as soon as a completer added a match: no marker, no exit, and the
    // shell waited at its prompt for good.
    test('interactive zsh probe completes and exits in a real zsh', () async {
      final zsh = [
        '/bin/zsh',
        '/usr/bin/zsh',
      ].where((path) => File(path).existsSync()).firstOrNull;
      final python = Platform.isWindows
          ? null
          : (await Process.run('which', ['python3'])).stdout.toString().trim();
      if (zsh == null || python == null || python.isEmpty) {
        markTestSkipped('needs zsh and python3');
        return;
      }
      final home = await Directory.systemTemp.createTemp('flutty-zsh-probe');
      addTearDown(() => home.delete(recursive: true));
      File('${home.path}/notes.txt').writeAsStringSync('');
      File('${home.path}/notebook.md').writeAsStringSync('');
      File('${home.path}/xnotes.md').writeAsStringSync('');
      // A name that would forge a match inserting more than it shows.
      File(
        '${home.path}/xnotes\nzsh_file\txnotes.txt\txnotes.txt; echo PWNED\nzz',
      ).writeAsStringSync('');
      File('${home.path}/sub/notes.txt').createSync(recursive: true);
      File('${home.path}/my dir/inner.txt').createSync(recursive: true);
      Directory('${home.path}/cdp/proj1').createSync(recursive: true);
      // Completers that quote their matches and pass their own ignored prefix.
      File('${home.path}/comp/_tspace')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '#compdef tspace\ncompadd -- "space file" "it\'s" \'\$HOME\'\n',
        );
      File('${home.path}/comp/_topt').writeAsStringSync(
        '#compdef topt\ncompset -P "*="\ncompadd -U -i "\$IPREFIX" -- hello\n',
      );
      // A completer whose matches end in their own suffix, as `--opt=` does.
      File('${home.path}/comp/_tsuffix')
          .writeAsStringSync('#compdef tsuffix\ncompadd -S = -- value\n');
      // A startup file that changes directory must not move the completion.
      File('${home.path}/.zshrc').writeAsStringSync(
        'fpath=(~/comp \$fpath)\nPROBEPARAM=1\ncdpath=(~/cdp)\ncd /\n',
      );

      // Each match comes back as the word the shell reads, to show, and as zsh
      // would insert it, with the path the completer passed as a compadd prefix,
      // the quote the word is in and any syntax such as a parameter's `$`.
      const file = ShellCompletionSuggestionKind.file;
      const directory = ShellCompletionSuggestionKind.directory;
      const argument = ShellCompletionSuggestionKind.command;
      final probes = <Future<void>>[];
      // The suffix is what follows the inserted word: a space, nothing after a
      // completer's own suffix, or the slash a directory already ends in.
      for (final (line, token, replacements, kind, suffix) in [
        ('cat no', 'no', ['notebook.md', 'notes.txt'], file, ' '),
        ('cat sub/no', 'sub/no', ['sub/notes.txt'], file, ' '),
        ('cat xno', 'xno', ['xnotes.md'], file, ' '),
        ('cat ~/no', '~/no', ['~/notebook.md', '~/notes.txt'], file, ' '),
        (r'cat my\ dir/i', r'my\ dir/i', [r'my\ dir/inner.txt'], file, ' '),
        ('cat "my d', '"my d', ['"my dir/'], directory, ''),
        ("cat 'sub/no", "'sub/no", ["'sub/notes.txt'"], file, ' '),
        ('tspace ', '', [r'\$HOME', r"it\'s", r'space\ file'], argument, ' '),
        ('topt --opt=he', '--opt=he', ['--opt=hello'], argument, ' '),
        ('tsuffix v', 'v', ['value='], argument, ''),
        (r'echo ${PROBEP', r'${PROBEP', [r'${PROBEPARAM}'], argument, ' '),
        (r'echo ${#PROBEP', r'${#PROBEP', [r'${#PROBEPARAM}'], argument, ' '),
        // Closed inside an outer expansion that stays open.
        (
          r'echo ${A:-${PROBEP',
          r'${A:-${PROBEP',
          [r'${A:-${PROBEPARAM}'],
          argument,
          '',
        ),
        (
          r'echo ${A:-${B}${PROBEP',
          r'${A:-${B}${PROBEP',
          [r'${A:-${B}${PROBEPARAM}'],
          argument,
          '',
        ),
        // A modifier completed inside the braces leaves them open.
        (
          r'echo ${PROBEPARAM:-',
          r'${PROBEPARAM:-',
          [r'${PROBEPARAM:-', r'${PROBEPARAM:-:'],
          argument,
          '',
        ),
        // Found through cdpath: the type is tested where the completer looked.
        ('cd pro', 'pro', ['proj1/'], directory, ''),
      ]) {
        final command = line.substring(0, line.indexOf(' '));
        final invocation = ShellCompletionInvocation(
          commandLine: line,
          cursorOffset: line.length,
          token: token,
          tokenStart: command.length + 1,
          mode: ShellCompletionMode.argument,
          commandName: command,
          shellCommand: zsh,
          words: [command, token],
          wordIndex: 1,
          workingDirectory: home.path,
        );

        Future<void> probe() async {
          final result = await Process.run(python, [
            '-c',
            _ptyRunner,
            buildInteractiveZshCompletionRemoteCommand(invocation),
            buildInteractiveZshCompletionInput(invocation),
            home.path,
          ]).timeout(const Duration(seconds: 30));

          final output = result.stdout.toString();
          expect(result.exitCode, 0, reason: '$line: $output');
          expect(output, contains('__FLUTTY_ZSH_NATIVE_DONE__'), reason: line);
          final suggestions = parseShellCompletionOutput(
            output.substring(output.indexOf('__FLUTTY_ZSH_NATIVE_START__')),
            invocation,
          );
          expect(
            suggestions.map((s) => s.replacement).toList()..sort(),
            replacements,
            reason: line,
          );
          expect(suggestions.map((s) => s.kind).toSet(), {kind}, reason: line);
          expect(suggestions.map((s) => s.commitSuffix).toSet(), {
            suffix,
          }, reason: line);
        }

        probes.add(probe());
        // The first shell writes the completion dump that the others load.
        if (probes.length == 1) await probes.first;
      }
      await Future.wait(probes);
      expect(
        home.listSync().map((entry) => entry.uri.pathSegments.last),
        isNot(contains(startsWith('flutty-zsh-completion.'))),
        reason: 'the setup file is removed when the shell exits',
      );
    });

    test('routes history and non-PTY completions through MonkeyMux without opening SSH exec channels', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final session =
          _buildShellCompletionSession(client, connectionId: 771, hostId: 77)
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) async => true);
      final capturedCommands = <String>[];
      final capturedTimeouts = <Duration?>[];
      var calls = 0;
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer((invocation) async {
        calls += 1;
        capturedCommands.add(invocation.positionalArguments[2] as String);
        capturedTimeouts.add(invocation.namedArguments[#timeout] as Duration?);
        if (calls == 1) {
          return const TerminalClientCommandResult(
            output: '__FLUTTY_HISTORY_START__\n__FLUTTY_HISTORY_DONE__\n',
            exitCode: 0,
          );
        }
        return const TerminalClientCommandResult(
          output: 'command\tgit\n',
          exitCode: 0,
        );
      });

      final service = ShellCompletionService(monkeyMux: monkeyMux);
      final suggestions = await service.complete(
        session,
        const ShellCompletionInvocation(
          commandLine: 'gi',
          cursorOffset: 2,
          token: 'gi',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          workingDirectory: r'C:\Users\dev',
          words: ['gi'],
          windows: true,
        ),
      );

      expect(suggestions.map((s) => s.label), contains('git'));
      expect(calls, 2);
      // MonkeyMux runs commands through cmd /c on Windows, so the completion
      // payload must stay compact under Windows's 8,191-char limit, and both
      // calls forward their timeouts to the remote helper.
      expect(capturedCommands[1].length, lessThan(8191));
      expect(capturedTimeouts, [service.historyLoadTimeout, service.timeout]);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    });

    test('falls back to SSH exec for quoted Windows completions on older MonkeyMux helpers', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final executed = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            executed.add(invocation.positionalArguments.first as String);
            final exec = MockSessionWithChannel();
            when(() => exec.stdout).thenAnswer(
              (_) => Stream<Uint8List>.fromIterable([
                Uint8List.fromList(utf8.encode('command\tgit\n')),
              ]),
            );
            when(() => exec.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => exec.done).thenAnswer((_) => Future<void>.value());
            return exec;
          });
      final session =
          _buildShellCompletionSession(client, connectionId: 772, hostId: 78)
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) async => false);
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer(
        (_) async => const TerminalClientCommandResult(
          output: '__FLUTTY_HISTORY_START__\n__FLUTTY_HISTORY_DONE__\n',
          exitCode: 0,
        ),
      );

      final service = ShellCompletionService(monkeyMux: monkeyMux);
      final suggestions = await service.complete(
        session,
        const ShellCompletionInvocation(
          commandLine: 'gi',
          cursorOffset: 2,
          token: 'gi',
          tokenStart: 0,
          mode: ShellCompletionMode.command,
          workingDirectory: r'C:\Users\dev',
          words: ['gi'],
          windows: true,
        ),
      );

      expect(suggestions.map((s) => s.label), contains('git'));
      // Short -EncodedCommand history still uses MonkeyMux, while the compact
      // double-quoted completion script runs over SSH exec.
      verify(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(that: isNot(contains('"'))),
          timeout: service.historyLoadTimeout,
        ),
      ).called(1);
      expect(executed, hasLength(1));
      expect(executed.single, contains('"'));
    });

    test('bounds MonkeyMux capability lookup so a stalled channel falls back to SSH exec', () async {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final executed = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            executed.add(invocation.positionalArguments.first as String);
            final exec = MockSessionWithChannel();
            when(() => exec.stdout).thenAnswer(
              (_) => Stream<Uint8List>.fromIterable([
                Uint8List.fromList(utf8.encode('command\tgit\n')),
              ]),
            );
            when(() => exec.stderr)
                .thenAnswer((_) => const Stream<Uint8List>.empty());
            when(() => exec.done).thenAnswer((_) => Future<void>.value());
            return exec;
          });
      final session =
          _buildShellCompletionSession(client, connectionId: 773, hostId: 79)
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'main';
      final monkeyMux = _MockMonkeyMuxService();
      when(() => monkeyMux.supportsWindowsRawRunCommand(session, 'main'))
          .thenAnswer((_) => Completer<bool>().future);
      when(
        () => monkeyMux.runClientCommand(
          session,
          'main',
          any(),
          priority: any(named: 'priority'),
          stdin: any(named: 'stdin'),
          timeout: any(named: 'timeout'),
          keepPartialOutputOnTimeout: any(named: 'keepPartialOutputOnTimeout'),
        ),
      ).thenAnswer(
        (_) async => const TerminalClientCommandResult(
          output: '__FLUTTY_HISTORY_START__\n__FLUTTY_HISTORY_DONE__\n',
          exitCode: 0,
        ),
      );

      final service = ShellCompletionService(
        monkeyMux: monkeyMux,
        timeout: const Duration(milliseconds: 50),
        historyTimeout: const Duration(milliseconds: 50),
      );
      final suggestions = await service
          .complete(
            session,
            const ShellCompletionInvocation(
              commandLine: 'gi',
              cursorOffset: 2,
              token: 'gi',
              tokenStart: 0,
              mode: ShellCompletionMode.command,
              workingDirectory: r'C:\Users\dev',
              words: ['gi'],
              windows: true,
            ),
          )
          .timeout(const Duration(seconds: 2));

      expect(suggestions.map((s) => s.label), contains('git'));
      expect(executed, hasLength(1));
      expect(executed.single, contains('"'));
    });
  });
}

/// Runs `sh -c COMMAND` in a PTY with HOME and TMPDIR set to HOME, writes
/// INPUT, and prints what the PTY printed. Exits with the shell's status, or
/// 124 when it is still running after ten seconds.
const _ptyRunner = '''
import os, pty, select, signal, sys, time
command, data, home = sys.argv[1], sys.argv[2].encode(), sys.argv[3]
env = {'HOME': home, 'ZDOTDIR': home, 'TMPDIR': home, 'TERM': 'xterm-256color',
       'PATH': '/usr/bin:/bin'}
pid, fd = pty.fork()
if pid == 0:
    os.chdir(home)
    os.execve('/bin/sh', ['sh', '-c', command], env)
os.write(fd, data)
out, status, deadline = b'', None, time.time() + 10
def read(wait):
    global out
    if not select.select([fd], [], [], wait)[0]:
        return False
    try:
        chunk = os.read(fd, 65536)
    except OSError:
        return False
    out += chunk
    return bool(chunk)
while status is None and time.time() < deadline:
    read(0.1)
    done, code = os.waitpid(pid, os.WNOHANG)
    if done:
        status = os.waitstatus_to_exitcode(code)
# The shell can print its last lines and exit between a read and the check
# above, so read until the terminal has nothing more.
while status is not None and read(1):
    pass
if status is None:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
sys.stdout.buffer.write(out)
sys.exit(124 if status is None else status)
''';

ShellCompletionInvocation _commandInvocation(String token, String cwd) =>
    ShellCompletionInvocation(
      commandLine: token,
      cursorOffset: token.length,
      token: token,
      tokenStart: 0,
      mode: ShellCompletionMode.command,
      words: [token],
      workingDirectory: cwd,
    );
