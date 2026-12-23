import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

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
  });
}
