import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

/// A Windows host that says which requests its connections made: `env` for a
/// shell with environment variables, `ask` for the default shell's name, or the
/// name of the shell that was started.
class _WindowsHost {
  static var _hosts = 0;
  static var _connections = 0;
  final _name = 'windows-${_hosts++}';

  String defaultShell = 'cmd';
  bool acceptsEnvironment = false;

  /// Shells that the host refuses to start, or that end at once with an error
  /// on the screen.
  final refused = <String>{};
  final broken = <String>{};

  /// Holds back what the host answers when asked for its default shell, and
  /// what it says to the start of a shell.
  Completer<void>? answering;
  Completer<void>? starting;
  final requests = <String>[];

  /// The requests since the last call.
  List<String> take() {
    final taken = [...requests];
    requests.clear();
    return taken;
  }

  SSHClient client({String version = 'SSH-2.0-OpenSSH_for_Windows_9.5'}) {
    final client = MockSshClient();
    when(() => client.remoteVersion).thenReturn(version);
    when(
      () => client.shell(
        pty: any(named: 'pty'),
        environment: any(named: 'environment'),
      ),
    ).thenAnswer((invocation) async {
      final plain = invocation.namedArguments[#environment] == null;
      requests.add(plain ? 'plain' : 'env');
      if (acceptsEnvironment || plain) return _shell();
      return Future.error(SSHChannelRequestError('env rejected'));
    });
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((invocation) async {
          if (invocation.namedArguments[#pty] == null) {
            requests.add('ask');
            final answer = defaultShell;
            final held = answering;
            return _shell(
              output: () async {
                await held?.future;
                return answer;
              },
            );
          }
          final command = invocation.positionalArguments.single as String;
          final name = RegExp(r'^\w+').stringMatch(command)!;
          requests.add(name);
          await starting?.future;
          if (refused.contains(name)) {
            return Future.error(SSHChannelRequestError('exec rejected'));
          }
          return broken.contains(name)
              ? _shell(output: () async => 'not found', ended: pumpEventQueue())
              : _shell(ended: ending?.future, screen: screen);
        });
    return client;
  }

  /// Ends the shells that start while it is set.
  Completer<void>? ending;

  /// What the shells that start while it is set write.
  Stream<Uint8List>? screen;

  // Like OpenSSH for Windows, which reports 0 for a missing program.
  SSHSession _shell({
    Future<String> Function()? output,
    Future<void>? ended,
    Stream<Uint8List>? screen,
  }) {
    final shell = MockSessionWithChannel();
    when(() => shell.stdout).thenAnswer(
      (_) => output == null
          ? screen ?? const Stream.empty()
          : Stream.fromFuture(output()).map(utf8.encode),
    );
    when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
    when(() => shell.exitCode).thenReturn(0);
    when(() => shell.done).thenAnswer((_) => ended ?? Completer<void>().future);
    return shell;
  }

  SshSession connect({
    SSHClient? over,
    String? hostKey = 'SHA256:a',
    HostProject? project,
  }) {
    final session = SshSession(
      connectionId: 88100 + _connections++,
      hostId: 1,
      client: over ?? client(),
      hostKeyFingerprint: hostKey,
      project: project,
      config: SshConnectionConfig(
        hostname: _name,
        port: 22,
        username: 'tester',
      ),
    );
    addTearDown(() => session.closeShell(waitForStreams: false));
    return session;
  }

  /// Opens a terminal on [session] and waits until nothing goes on.
  Future<void> open(SshSession session) async {
    await session.closeShell(waitForStreams: false);
    await session.getShell();
    await pumpEventQueue(times: 60);
  }
}

/// Registers tests from ssh_session_runtime_test.dart.
void registerDomainServicesSshSessionRuntimeTests() {
  group('ssh_session_runtime', () {
    testWidgets('Windows detection opening times out and closes a late probe', (
      tester,
    ) async {
      final client = MockSshClient();
      final shell = MockSessionWithChannel();
      final opening = Completer<SSHSession>();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      when(
        () => client.shell(
          pty: any(named: 'pty'),
          environment: any(named: 'environment'),
        ),
      ).thenThrow(SSHChannelRequestError('env rejected'));
      final commands = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) {
            commands.add(invocation.positionalArguments.first as String);
            return invocation.namedArguments[#pty] == null
                ? opening.future
                : Future.value(shell);
          });
      when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
      when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => shell.done).thenAnswer((_) => Completer<void>().future);
      final session = SshSession(
        connectionId: 88003,
        hostId: 1,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
      );
      final result = session.getShell();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(await result, same(shell));
      expect(commands, hasLength(2));
      expect(commands.last, startsWith('cmd.exe /d /k'));
      final lateProbe = MockSessionWithChannel();
      opening.complete(lateProbe);
      await tester.pump();
      verify(lateProbe.channel.destroy).called(1);
      verifyNever(() => lateProbe.stdout);
      await session.closeShell(waitForStreams: false);
      // The shell ignores EOF (done never completes), so the bounded close
      // destroys its channel instead of leaving the remote process running.
      await tester.pump(abandonedSshExecCloseGrace);
      verify(shell.channel.destroy).called(1);
    });

    group('the shell of a Windows host', () {
      late _WindowsHost host;
      setUp(() => host = _WindowsHost());

      test('is asked for by the first terminal as before', () async {
        const pty = SSHPtyConfig(width: 101, height: 33);
        final session = host.connect();
        await session.getShell(pty: pty);
        verifyInOrder([
          () => session.client.shell(
            pty: pty,
            environment: {
              'COLORTERM': 'truecolor',
              'TERM_PROGRAM': 'kitty',
              'KITTY_WINDOW_ID': '1',
              'FORCE_HYPERLINK': '1',
              'MONKEYSSH_SHELL_TOKEN': session.shellLineageToken,
            },
          ),
          () => session.client.execute(
            any(that: startsWith('powershell -NoProfile')),
          ),
          () => session.client.execute(
            'cmd.exe /d /k "set COLORTERM=truecolor&& '
            'set TERM_PROGRAM=kitty&& '
            'set KITTY_WINDOW_ID=1&& '
            'set FORCE_HYPERLINK=1&& '
            'set MONKEYSSH_SHELL_TOKEN=${session.shellLineageToken}"',
            pty: pty,
          ),
        ]);
        expect(host.requests, hasLength(3));
      });

      test('is known from the second terminal on', () async {
        final first = host.connect();
        await host.open(first);
        expect(host.take(), ['env', 'ask', 'cmd']);
        await host.open(first);
        expect(host.take(), ['cmd']);

        final reconnected = host.connect();
        await host.open(reconnected);
        expect(host.take(), ['cmd', 'ask']);
        await host.open(reconnected);
        expect(host.take(), ['cmd']);
      });

      test('starts a terminal in the directory of a project', () async {
        await host.open(host.connect());
        host.take();
        await host.open(
          host.connect(
            project: const HostProject(name: 'api', directory: '~/api'),
          ),
        );
        // Started by the PowerShell that changes the directory.
        expect(host.take(), ['powershell', 'ask']);
      });

      test('that changed counts from the next terminal on', () async {
        await host.open(host.connect());
        host.defaultShell = 'pwsh';
        final reconnected = host.connect();
        host.take();
        await host.open(reconnected);
        expect(host.take(), ['cmd', 'ask']);
        await host.open(reconnected);
        expect(host.take(), ['pwsh']);
      });

      for (final ends in [false, true]) {
        test('that is gone and ${ends ? 'ends at once' : 'is refused'} is '
            'asked for again', () async {
          host.defaultShell = 'pwsh';
          await host.open(host.connect());
          host
            ..defaultShell = 'cmd'
            ..take();
          (ends ? host.broken : host.refused).add('pwsh');
          host.answering = Completer<void>();

          final reconnected = host.connect();
          final opening = host.open(reconnected);
          await pumpEventQueue();
          host.answering!.complete();
          await opening;
          await pumpEventQueue();
          expect(
            host.take(),
            ends
                ? ['pwsh', 'ask', 'env', 'ask', 'cmd']
                : ['pwsh', 'env', 'ask', 'cmd'],
          );
          expect(reconnected.resumableShell, isNotNull);
          expect(
            reconnected.getOrCreateTerminal().buffer.getText().trim(),
            isEmpty,
          );
          await host.open(reconnected);
          expect(host.take(), ['cmd']);
        });
      }

      test('that ends every terminal gets one more try', () async {
        await host.open(host.connect());
        host
          ..broken.add('cmd')
          ..take();
        final session = host.connect();
        await host.open(session);
        expect(host.take(), ['cmd', 'ask', 'env', 'ask', 'cmd']);
        expect(session.resumableShell, isNull);
        expect(
          session.getOrCreateTerminal().buffer.getText(),
          contains('not found'),
        );
      });

      for (final (name, use, later, next) in [
        (
          'after a command',
          (SshSession session) => session.writeToShell('exit\r'),
          Duration.zero,
          ['env', 'ask', 'cmd'],
        ),
        (
          'after a startup command',
          (SshSession session) => session.typeStartupCommand(
            session.resumableShell!.channel,
            'start\r',
          ),
          Duration.zero,
          ['env', 'ask', 'cmd'],
        ),
        (
          'after a paste',
          (SshSession session) =>
              session.writeToShell('\x1b[200~exit\x1b[201~'),
          Duration.zero,
          ['env', 'ask', 'cmd'],
        ),
        (
          'after a while',
          (SshSession session) {},
          const Duration(seconds: 6),
          ['cmd', 'ask'],
        ),
        (
          'with its connection',
          (SshSession session) =>
              when(() => session.client.isClosed).thenReturn(true),
          Duration.zero,
          ['cmd', 'ask'],
        ),
      ]) {
        test('ends a terminal as before $name', () async {
          await host.open(host.connect());
          var now = DateTime(2026);
          await withClock(Clock(() => now), () async {
            final session = host.connect();
            host.ending = Completer<void>();
            await host.open(session);
            host.take();
            use(session);
            now = now.add(later);
            host.ending!.complete();
            await pumpEventQueue(times: 60);
            expect(host.take(), isEmpty);
            expect(session.resumableShell, isNull);
          });
          host.ending = null;
          await host.open(host.connect());
          expect(host.take(), next);
        });
      }

      test(
        'that ends after a reply of the terminal is asked for again',
        () async {
          await host.open(host.connect());
          final session = host.connect();
          await host.open(session);
          // Typed into the terminal before this one.
          session.writeToShell('dir\r');
          host.ending = Completer<void>();
          await host.open(session);
          host.take();
          for (final report in [
            '\x1b[?62c',
            '\x1b[I',
            '\x1b[1;1R',
            '\x1b[4;2\$y',
            '\x1b]11;rgb:00/00/00\x1b\\',
            '\x1bP>|kitty\x1b\\',
          ]) {
            session.writeToShell(report);
          }
          final ending = host.ending!;
          host.ending = null;
          ending.complete();
          await pumpEventQueue(times: 60);
          expect(host.take(), ['env', 'ask', 'cmd']);
          expect(session.resumableShell, isNotNull);
        },
      );

      for (final early in [true, false]) {
        test('that is gone passes a startup command on, '
            '${early ? 'before' : 'after'} the next one starts', () async {
          await host.open(host.connect());
          final session = host.connect();
          host.ending = Completer<void>();
          await host.open(session);
          final gone = session.resumableShell!.channel;
          final ending = host.ending!;
          host
            ..ending = null
            ..answering = Completer<void>();
          ending.complete();
          await pumpEventQueue(times: 60);
          expect(session.resumableShell, isNull);
          if (early) session.typeStartupCommand(gone, 'start\r');
          host.answering!.complete();
          await pumpEventQueue(times: 60);
          if (!early) session.typeStartupCommand(gone, 'start\r');
          await pumpEventQueue();
          final next = session.resumableShell!.channel;
          expect(next, isNot(same(gone)));
          verify(() => next.write(utf8.encode('start\r'))).called(1);
          verifyNever(() => gone.write(utf8.encode('start\r')));

          await session.closeShell(waitForStreams: false);
          session.typeStartupCommand(next, 'later\r');
          verify(() => next.write(utf8.encode('later\r'))).called(1);
        });
      }

      test('counts what was typed while it started', () async {
        await host.open(host.connect());
        final session = host.connect();
        final attached = host.ending = Completer<void>();
        await session.getShell(command: 'attach', returnToLoginShell: true);
        final starting = host.starting = Completer<void>();
        final ending = host.ending = Completer<void>();
        attached.complete();
        await pumpEventQueue();
        session.writeToShell('exit\r');
        starting.complete();
        await pumpEventQueue();
        host.take();
        ending.complete();
        await pumpEventQueue(times: 60);
        expect(host.take(), isEmpty);
        expect(session.resumableShell, isNull);
      });

      test('that is gone leaves what was typed after it to the next', () async {
        await host.open(host.connect());
        final session = host.connect()
          ..debugTerminalOutputFlushInterval = const Duration(minutes: 5);
        final screen = StreamController<Uint8List>();
        addTearDown(screen.close);
        host.screen = screen.stream;
        final ending = host.ending = Completer<void>();
        await host.open(session);
        // So much that the rest is read only after the shell has ended.
        screen.add(utf8.encode('b' * (512 * 1024)));
        await Future<void>.delayed(Duration.zero);
        expect(screen.isPaused, isTrue);
        host
          ..screen = null
          ..ending = null;
        ending.complete();
        await pumpEventQueue();
        session
          ..writeToShell('\x1b[1;1R')
          ..writeToShell('dir\r');
        await screen.close();
        await pumpEventQueue(times: 60);
        final next = session.resumableShell!.channel;
        verify(() => next.write(utf8.encode('dir\r'))).called(1);
      });

      test('that is gone is noticed after an open that was given up', () async {
        await host.open(host.connect());
        final session = host.connect();
        final late = host.starting = Completer<void>();
        final givenUp = expectLater(session.getShell(), throwsStateError);
        await pumpEventQueue();
        final ending = host.ending = Completer<void>();
        host.starting = null;
        await host.open(session);
        host.ending = null;
        late.complete();
        await givenUp;
        await pumpEventQueue();
        host.take();
        ending.complete();
        await pumpEventQueue(times: 60);
        expect(host.take(), ['env', 'ask', 'cmd']);
        expect(session.resumableShell, isNotNull);
      });

      test('that the host does not start by name is not remembered', () async {
        host.refused.add('cmd');
        final session = host.connect();
        await host.open(session);
        await host.open(session);
        const requests = ['env', 'ask', 'cmd', 'plain'];
        expect(host.take(), [...requests, ...requests]);
      });

      test('that failed does not come back with an earlier answer', () async {
        host.defaultShell = 'pwsh';
        await host.open(host.connect());
        final answering = host.answering = Completer<void>();
        final ending = host.ending = Completer<void>();
        await host.open(host.connect());
        host
          ..answering = null
          ..ending = null
          ..defaultShell = 'cmd'
          ..take();
        ending.complete();
        await pumpEventQueue(times: 60);
        expect(host.take(), ['env', 'ask', 'cmd']);
        answering.complete();
        await pumpEventQueue();
        await host.open(host.connect());
        expect(host.take(), ['cmd', 'ask']);
      });

      test('that failed is not tried again when another terminal learns it at '
          'that moment', () async {
        for (var turns = 0; turns < 12; turns++) {
          host = _WindowsHost();
          final starting = host.starting = Completer<void>();
          final other = host.open(host.connect());
          await pumpEventQueue();
          host.starting = null;
          await host.open(host.connect());
          final ending = host.ending = Completer<void>();
          await host.open(host.connect());
          host
            ..ending = null
            ..take();
          ending.complete();
          for (var turn = 0; turn < turns; turn++) {
            await null;
          }
          starting.complete();
          await other;
          await pumpEventQueue(times: 60);
          expect(host.take(), ['env', 'ask', 'cmd'], reason: '$turns turns');
        }
      });

      for (final (name, connect) in [
        ('host key', () => host.connect(hostKey: 'SHA256:b')),
        (
          'version',
          () => host.connect(
            over: host.client(version: 'SSH-2.0-OpenSSH_for_Windows_10.0'),
          ),
        ),
      ]) {
        test('is asked for as before with another $name', () async {
          await host.open(host.connect());
          host.take();
          await host.open(connect());
          expect(host.take(), ['env', 'ask', 'cmd']);
        });
      }

      test('is not known without a verified host key', () async {
        await host.open(host.connect(hostKey: null));
        await host.open(host.connect(hostKey: null));
        expect(host.take(), ['env', 'ask', 'cmd', 'env', 'ask', 'cmd']);
      });

      test('is not used for another server at the address', () async {
        await host.open(host.connect());
        host
          ..acceptsEnvironment = true
          ..take();
        await host.open(host.connect(hostKey: 'SHA256:b'));
        expect(host.take(), ['env']);
      });

      test('is never asked for when it takes environment variables', () async {
        host.acceptsEnvironment = true;
        for (final session in [host.connect(), host.connect()]) {
          await host.open(session);
          await host.open(session);
        }
        expect(host.take(), ['env', 'env', 'env', 'env']);
      });

      test('is asked for by each terminal until one has the answer', () async {
        host
          ..defaultShell = 'pwsh'
          ..answering = Completer<void>();
        final opening = [host.open(host.connect()), host.open(host.connect())];
        await pumpEventQueue();
        opening.add(host.open(host.connect()));
        await pumpEventQueue();
        expect(host.take(), ['env', 'env', 'ask', 'ask', 'env', 'ask']);
        host.answering!.complete();
        await Future.wait(opening);
        expect(host.take(), ['pwsh', 'pwsh', 'pwsh']);
        await host.open(host.connect());
        expect(host.take(), ['pwsh', 'ask']);
      });

      test('is asked for once by two terminals opened together', () async {
        await host.open(host.connect());
        host.take();
        final client = host.client();
        await Future.wait([
          host.open(host.connect(over: client)),
          host.open(host.connect(over: client)),
        ]);
        expect(host.take(), unorderedEquals(['cmd', 'cmd', 'ask']));
      });

      for (final (name, answer) in [('says nothing', ''), ('fails', null)]) {
        test('stays known when the connection $name while asked', () async {
          host.defaultShell = 'pwsh';
          await host.open(host.connect());
          final answering = host.answering = Completer<void>();
          host
            ..defaultShell = answer ?? 'cmd'
            ..take();
          await host.open(host.connect());
          expect(host.take(), ['pwsh', 'ask']);
          if (answer == null) {
            answering.completeError(SSHStateError('Transport is closed'));
          } else {
            answering.complete();
          }
          await pumpEventQueue();
          host.answering = null;
          await host.open(host.connect());
          expect(host.take(), ['pwsh', 'ask']);
        });
      }

      test('is not known after a guess', () async {
        host.defaultShell = '';
        final session = host.connect();
        await host.open(session);
        await host.open(session);
        expect(host.take(), ['env', 'ask', 'cmd', 'env', 'ask', 'cmd']);
      });
    });

    group('concurrent shell opens', () {
      late MockSshClient client;
      late SshSession session;
      late MockSessionWithChannel shell;

      setUp(() {
        client = MockSshClient();
        shell = MockSessionWithChannel();
        session = SshSession(
          connectionId: 123,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'tester',
          ),
        );
        when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Completer<void>().future);
      });

      tearDown(() => session.closeShell(waitForStreams: false));

      test('a completed shell without a screen listener is never reused and preserves terminal ownership', () async {
        final done = Completer<void>();
        final next = MockSessionWithChannel();
        final nextStdout = StreamController<Uint8List>();
        addTearDown(nextStdout.close);
        when(() => client.isClosed).thenReturn(false);
        when(() => shell.done).thenAnswer((_) => done.future);
        when(() => next.stdout).thenAnswer((_) => nextStdout.stream);
        when(() => next.stderr).thenAnswer((_) => const Stream.empty());
        when(() => next.done).thenAnswer((_) => Completer<void>().future);
        var opens = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => opens++ == 0 ? shell : next);

        Future<SSHSession> open() =>
            session.getShell(requestPty: false, command: 'attach');
        final terminalBefore = session.getOrCreateTerminal();
        expect(await open(), same(shell));
        done.complete();
        await pumpEventQueue();
        expect(session.resumableShell, isNull);
        expect(session.terminal, same(terminalBefore));
        verify(shell.close).called(1);
        expect(await Future.wait([open(), open()]), [same(next), same(next)]);
        expect(opens, 2);
        expect(session.terminal, same(terminalBefore));
        nextStdout.add(Uint8List.fromList('reopened-ok\r\n'.codeUnits));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await pumpEventQueue();
        expect(terminalBefore.buffer.getText(), contains('reopened-ok'));
      });

      test(
        'completed shell drains trailing stdout after done before retiring',
        () async {
          final done = Completer<void>();
          final stdoutController = StreamController<Uint8List>();
          when(() => client.isClosed).thenReturn(false);
          when(() => shell.stdout).thenAnswer((_) => stdoutController.stream);
          when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
          when(() => shell.done).thenAnswer((_) => done.future);
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async => shell);

          final terminal = session.getOrCreateTerminal();
          expect(
            await session.getShell(requestPty: false, command: 'attach'),
            same(shell),
          );

          done.complete();
          await Future<void>.delayed(const Duration(milliseconds: 10));
          stdoutController.add(Uint8List.fromList('final-line\r\n'.codeUnits));
          await stdoutController.close();
          await pumpEventQueue();

          expect(terminal.buffer.getText(), contains('final-line'));
          expect(session.resumableShell, isNull);
          verify(shell.close).called(1);
        },
      );

      test('ordinary getters share one pending channel negotiation', () async {
        final opening = Completer<SSHSession>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => opening.future);
        final first = session.getShell(requestPty: false, command: 'first');
        final second = session.getShell(requestPty: false, command: 'second');
        final results = Future.wait([first, second]);
        opening.complete(shell);

        expect(await results, [same(shell), same(shell)]);
        expect(await session.getShell(), same(shell));
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
        verifyNever(shell.close);
      });

      test(
        'ordinary getters wait for forceNew teardown before joining',
        () async {
          final opening = Completer<SSHSession>();
          final started = Completer<void>();
          final commands = <String>[];
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) {
                commands.add(invocation.positionalArguments.first as String);
                if (!started.isCompleted) started.complete();
                return opening.future;
              });
          final replacement = session.getShell(
            requestPty: false,
            command: 'replacement',
            forceNew: true,
          );
          final ordinary = session.getShell(
            requestPty: false,
            command: 'ordinary',
          );
          final results = Future.wait([replacement, ordinary]);
          await started.future;
          opening.complete(shell);

          expect(await results, [same(shell), same(shell)]);
          expect(commands, hasLength(1));
          expect(commands.single, endsWith("sh 'replacement'"));
        },
      );

      test('failed shared negotiation can be retried', () async {
        final opening = Completer<SSHSession>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => opening.future);
        final failure = StateError('channel rejected');
        final first = expectLater(
          session.getShell(requestPty: false, command: 'first'),
          throwsA(same(failure)),
        );
        final second = expectLater(
          session.getShell(requestPty: false, command: 'first'),
          throwsA(same(failure)),
        );
        opening.completeError(failure);
        await Future.wait([first, second]);
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        expect(
          await session.getShell(requestPty: false, command: 'retry'),
          same(shell),
        );
      });

      test(
        'forceNew invalidates an older open without losing the new one',
        () async {
          final oldOpening = Completer<SSHSession>();
          final newOpening = Completer<SSHSession>();
          final replacementStarted = Completer<void>();
          final discarded = MockSessionWithChannel();
          var opens = 0;
          when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
            _,
          ) {
            if (opens++ == 0) return oldOpening.future;
            if (!replacementStarted.isCompleted) replacementStarted.complete();
            return newOpening.future;
          });
          final oldResult = expectLater(
            session.getShell(requestPty: false, command: 'old'),
            throwsA(isA<StateError>()),
          );
          final replacement = session.getShell(
            requestPty: false,
            command: 'new',
            forceNew: true,
          );
          await replacementStarted.future;
          oldOpening.complete(discarded);
          await oldResult;
          final joined = session.getShell(
            requestPty: false,
            command: 'ignored',
          );
          final results = Future.wait([replacement, joined]);
          newOpening.complete(shell);

          expect(await results, [same(shell), same(shell)]);
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(2);
          verify(discarded.channel.destroy).called(1);
          verifyNever(() => discarded.stdout);
        },
      );
    });

    test(
      'shell arriving after close is discarded without replacing a new shell',
      () async {
        final client = MockSshClient();
        final lateShell = MockSessionWithChannel();
        final replacement = MockSessionWithChannel();
        final opening = Completer<SSHSession>();
        final session = SshSession(
          connectionId: 123,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'tester',
          ),
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) => opening.future);
        for (final shell in [lateShell, replacement]) {
          when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
          when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
          when(() => shell.done).thenAnswer((_) => Completer<void>().future);
        }
        addTearDown(() => session.closeShell(waitForStreams: false));

        final pending = session.getShell(requestPty: false, command: 'first');
        final rejected = expectLater(pending, throwsA(isA<StateError>()));
        await session.closeShell(waitForStreams: false);
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => replacement);
        expect(
          await session.getShell(requestPty: false, command: 'second'),
          same(replacement),
        );
        opening.complete(lateShell);
        await rejected;
        expect(await session.getShell(), same(replacement));
        verify(lateShell.channel.destroy).called(1);
        verifyNever(() => lateShell.stdout);
      },
    );

    test(
      'drains backpressure-paused stdout before emitting shellDoneStream',
      () async {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        final stdoutController = StreamController<Uint8List>();
        final stderrController = StreamController<Uint8List>();
        final shellDone = Completer<void>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => stdoutController.stream);
        when(() => shell.stderr).thenAnswer((_) => stderrController.stream);
        when(() => shell.done).thenAnswer((_) => shellDone.future);

        final session = SshSession(
          connectionId: 88010,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'tester',
          ),
        );
        addTearDown(() async {
          if (!stdoutController.isClosed) await stdoutController.close();
          if (!stderrController.isClosed) await stderrController.close();
          await session.closeShell(waitForStreams: false);
        });

        await session.getShell();
        final terminal = session.getOrCreateTerminal();
        var doneEmitted = false;
        final doneSub = session.shellDoneStream.listen((_) {
          doneEmitted = true;
        });
        addTearDown(doneSub.cancel);

        // Hold the burst until shell exit. An immediate flush can parse it
        // below the low watermark before the test observes the pause.
        session.debugTerminalOutputFlushInterval = const Duration(minutes: 5);
        stdoutController.add(
          Uint8List.fromList(utf8.encode('a' * (512 * 1024))),
        );
        await Future<void>.delayed(Duration.zero);
        expect(stdoutController.isPaused, isTrue);

        // Queue final output while paused, then signal shell exit before EOF.
        stdoutController.add(
          Uint8List.fromList(utf8.encode('\nFINAL-EXIT-MARKER\n')),
        );
        shellDone.complete();
        await pumpEventQueue();

        // Must wait for stdout/stderr EOF rather than emitting done early.
        expect(doneEmitted, isFalse);

        await stdoutController.close();
        await stderrController.close();
        await pumpEventQueue();

        expect(doneEmitted, isTrue);
        expect(terminal.buffer.getText(), contains('FINAL-EXIT-MARKER'));
      },
    );

    test('drains backpressure-paused stdout before replacing command with login shell', () async {
      final client = MockSshClient();
      final commandShell = MockSessionWithChannel();
      final loginShell = MockSessionWithChannel();
      final stdoutController = StreamController<Uint8List>();
      final stderrController = StreamController<Uint8List>();
      final commandDone = Completer<void>();
      final loginOpen = Completer<SSHSession>();

      var executeCalls = 0;
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
        executeCalls += 1;
        return executeCalls == 1
            ? Future<SSHSession>.value(commandShell)
            : loginOpen.future;
      });
      when(() => commandShell.stdout)
          .thenAnswer((_) => stdoutController.stream);
      when(() => commandShell.stderr)
          .thenAnswer((_) => stderrController.stream);
      when(() => commandShell.done).thenAnswer((_) => commandDone.future);
      when(() => loginShell.stdout).thenAnswer((_) => const Stream.empty());
      when(() => loginShell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => loginShell.done).thenAnswer((_) => Completer<void>().future);

      final session = SshSession(
        connectionId: 88011,
        hostId: 1,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
      );
      addTearDown(() async {
        if (!stdoutController.isClosed) await stdoutController.close();
        if (!stderrController.isClosed) await stderrController.close();
        if (!loginOpen.isCompleted) loginOpen.complete(loginShell);
        await session.closeShell(waitForStreams: false);
      });

      await session.getShell(command: 'echo hi', returnToLoginShell: true);
      final terminal = session.getOrCreateTerminal();
      var commandCompleted = false;
      final completedSub = session.shellCommandCompletedStream.listen((_) {
        commandCompleted = true;
      });
      addTearDown(completedSub.cancel);

      // Keep stdout paused until command exit regardless of parser speed.
      session.debugTerminalOutputFlushInterval = const Duration(minutes: 5);
      stdoutController.add(Uint8List.fromList(utf8.encode('b' * (512 * 1024))));
      await Future<void>.delayed(Duration.zero);
      expect(stdoutController.isPaused, isTrue);

      // Queue final output while paused and signal command exit. Even though
      // the done-handler flush clears the active pause flag, replacement must
      // still wait for stdout/stderr EOF before cancelling subscriptions.
      stdoutController.add(
        Uint8List.fromList(utf8.encode('\nFINAL-REPLACE-MARKER\n')),
      );
      commandDone.complete();
      await pumpEventQueue();

      expect(commandCompleted, isFalse);

      await stdoutController.close();
      await stderrController.close();
      await pumpEventQueue();

      expect(commandCompleted, isTrue);
      expect(terminal.buffer.getText(), contains('FINAL-REPLACE-MARKER'));

      loginOpen.complete(loginShell);
      expect(await session.getShell(), same(loginShell));
    });

    group('terminal output diagnostics', () {
      late DiagnosticsLogService log;

      setUp(() {
        log = DiagnosticsLogService.debugInstance = DiagnosticsLogService(
          enabled: true,
        );
      });

      tearDown(() {
        DiagnosticsLogService.debugInstance = null;
        log.dispose();
      });

      /// Runs [body] with an open shell and an empty log.
      void withShell(
        void Function(
          FakeAsync async,
          SshSession session,
          void Function(String data) receive,
        )
        body,
      ) => fakeAsync((async) {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        final stdout = StreamController<Uint8List>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => stdout.stream);
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Completer<void>().future);
        final session = SshSession(
          connectionId: 88012,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'tester',
          ),
        )..getOrCreateTerminal();
        unawaited(session.getShell(requestPty: false, command: 'attach'));
        async.elapse(const Duration(seconds: 2));
        log.clear();
        body(
          async,
          session,
          (data) => stdout.add(Uint8List.fromList(utf8.encode(data))),
        );
        unawaited(session.closeShell(waitForStreams: false));
        unawaited(stdout.close());
        async.elapse(abandonedSshExecCloseGrace);
      });

      List<DiagnosticsLogEntry> logged(String message) => [
        for (final entry in log.snapshot())
          if (entry.message == message) entry,
      ];

      int summed(String field) => logged('io_summary')
          .fold(0, (sum, entry) => sum + ((entry.fields[field] as int?) ?? 0));

      test('an animated title is counted rather than logged per frame', () {
        withShell((async, session, receive) {
          for (var frame = 0; frame < 30; frame += 1) {
            final spinner = r'|/-\'[frame % 4];
            receive('\x1b]0;$spinner Working\x07\r$spinner step $frame');
            async.elapse(const Duration(milliseconds: 100));
          }
        });

        // A pump is timed with a real clock, so a busy machine can make some of
        // them slow enough to be logged on their own.
        final pumps = logged('pump');
        for (final pump in pumps) {
          expect(pump.fields['durationMs'], greaterThanOrEqualTo(8));
        }
        expect(summed('parsePumps') + pumps.length, 30);
        expect(summed('titleChanges'), 30);
        final summaries = logged('io_summary');
        expect(summaries.length, lessThanOrEqualTo(4));
        for (final summary in summaries) {
          expect(summary.fields['worstSliceMs'], isA<int>());
        }
        expect(logged('window_title_changed'), hasLength(1));
        expect(logged('icon_name_changed'), hasLength(1));
        expect(log.exportText(), isNot(contains('Working')));
      });

      test('a pump that leaves a backlog is logged with all its fields', () {
        withShell((async, session, receive) {
          // Far more than one frame's budget can parse.
          receive('line of output\r\n' * (128 * 1024));
          async.flushMicrotasks();
          session.debugFlushPendingTerminalOutput();

          final pump = logged('pump').single;
          expect(pump.category, 'terminal.parse');
          expect(pump.fields.keys, [
            'connectionId',
            'slices',
            'chars',
            'durationMs',
            'worstSliceMs',
            'remainingChars',
            'heldChars',
          ]);
          expect(pump.fields['remainingChars'], greaterThan(0));
          expect(pump.fields['chars'], greaterThan(0));
        });
      });

      test('title entries mark only a title appearing or going away', () {
        withShell((async, session, receive) {
          for (final title in ['first', 'second', '', '', 'third']) {
            receive('\x1b]0;$title\x07');
            async.elapse(const Duration(milliseconds: 100));
          }
          expect(session.windowTitle, 'third');
          expect(session.iconName, 'third');
        });

        expect(
          logged('window_title_changed').map((e) => e.fields['hasTitle']),
          [true, false, true],
        );
        expect(logged('icon_name_changed').map((e) => e.fields['hasIcon']), [
          true,
          false,
          true,
        ]);
        expect(summed('titleChanges'), 4);
      });

      test('closing the shell reports a pump after the last summary', () {
        withShell((async, session, receive) {
          // Longer than the default, so no chunk is parsed as it arrives.
          session.debugTerminalOutputFlushInterval = const Duration(
            milliseconds: 10,
          );
          receive('first');
          async.elapse(const Duration(milliseconds: 995));
          // Arrives before the summary at 1 s and is parsed after it.
          receive('second');
          async.elapse(const Duration(milliseconds: 100));
          expect(summed('stdoutChunks'), 2);
        });

        expect(summed('stdoutChunks'), 2);
        expect(summed('parsePumps') + logged('pump').length, 2);
      });

      test('closing the shell reports a title after the last summary', () {
        withShell((async, session, receive) {
          receive('first');
          async.elapse(const Duration(milliseconds: 900));
          // A frame that is never closed is held back past the summary at 1 s.
          receive('\x1b[?2026h\x1b]0;held\x07');
          async.elapse(const Duration(milliseconds: 150));
          expect(summed('stdoutChunks'), 2);
          expect(session.windowTitle, isNull);

          async.elapse(const Duration(milliseconds: 150));
          expect(session.windowTitle, 'held');
          expect(summed('titleChanges'), 0);
        });

        expect(summed('titleChanges'), 1);
      });
    });
  });
}
