// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/controllers/acp_inline_terminal_controller.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../support/fake_acp_session_manager.dart';

final class _RekeyableFakeManager extends FakeAcpSessionManager {
  _RekeyableFakeManager({required super.sessions, required this.rekeys});

  final Stream<AcpSessionRekey> rekeys;

  @override
  Stream<AcpSessionRekey> get sessionRekeys => rekeys;
}

final class _FakeInlineProcess implements AcpInlineTerminalProcess {
  final outputController = StreamController<List<int>>.broadcast();
  final exit = Completer<int?>();
  final written = <List<int>>[];
  final resizes = <(int, int)>[];
  bool stopped = false;
  bool closed = false;

  @override
  Stream<List<int>> get output => outputController.stream;

  @override
  Future<int?> get exitStatus => exit.future;

  @override
  void write(List<int> bytes) => written.add(bytes);

  @override
  void resize(int columns, int rows) => resizes.add((columns, rows));

  @override
  void stop() {
    stopped = true;
    close();
  }

  @override
  void close() {
    closed = true;
    if (!exit.isCompleted) exit.complete(null);
  }

  void emit(String text) => outputController.add(utf8.encode(text));

  String get writtenText =>
      utf8.decode(written.expand((chunk) => chunk).toList());
}

AcpSessionKey _sessionKey({String sessionId = 'session-1'}) => AcpSessionKey.of(
  hostId: 1,
  providerId: 'builtin:copilot-cli',
  bridgeId: 'bridge-1',
  acpSessionId: sessionId,
);

/// Registers tests for `AcpInlineTerminalSession`, `AcpInlineTerminalRegistry`,
/// command construction, and timeline merging.
void registerPresentationControllersAcpInlineTerminalControllerTests() {
  group('acp_inline_terminal_controller', () {
    test('buildAcpInlineTerminalCommand wraps POSIX command with cwd', () {
      final cmd = buildAcpInlineTerminalCommand(
        'git status | head -n 5',
        isWindows: false,
        workingDirectory: '~/my repo',
      );
      // Uses login-shell-safe /bin/sh dispatcher so fish/tcsh never parse it.
      expect(cmd, contains('/bin/sh'));
      expect(cmd, contains('monkeyssh-inline-terminal'));
      // Decoded payload contains profile sourcing, COLORTERM, cd, and command
      // (either plain or octal-escaped via the decoder script).
      expect(cmd, anyOf(contains('git status'), contains('printf')));
    });

    test(
      'buildAcpInlineTerminalCommand builds interactive PowerShell for Windows',
      () {
        final cmd = buildAcpInlineTerminalCommand(
          'git status',
          isWindows: true,
          workingDirectory: '/C:/Users/dev/repo',
        );
        expect(cmd, startsWith('powershell -NoLogo -NoProfile '));
        expect(cmd, isNot(contains('-NonInteractive')));
        expect(cmd, contains('-EncodedCommand '));

        final encoded = cmd.split('-EncodedCommand ').last;
        final bytes = base64.decode(encoded);
        final units = <int>[
          for (var i = 0; i < bytes.length; i += 2)
            bytes[i] | (bytes[i + 1] << 8),
        ];
        final script = String.fromCharCodes(units);
        expect(script, contains(r"$ErrorActionPreference='Continue';"));
        expect(script, contains('Set-Location -LiteralPath'));
        expect(script, contains('-ErrorAction Stop'));
        expect(script, isNot(contains('-ErrorAction SilentlyContinue')));
        expect(script, contains(r'C:\Users\dev\repo'));
        expect(script, contains('git status'));
        expect(script, contains(r'$LASTEXITCODE'));
      },
    );

    test('startAcpInlineTerminalOverSsh waits for buffered output and destroys abandoned channels', () async {
      registerFallbackValue(const SSHPtyConfig());
      registerFallbackValue(Uint8List(0));
      registerFallbackValue(SSHSignal.TERM);
      final session = MockSshSession();
      final channel = MockSSHSession();
      final sshChannel = MockUnderlyingSshChannel();
      final stdout = StreamController<Uint8List>()
        ..add(Uint8List.fromList(utf8.encode('hello from pty\r\n')));
      final done = Completer<void>();

      when(() => session.remoteIsWindows).thenReturn(false);
      when(() => channel.stdout).thenAnswer((_) => stdout.stream);
      when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
      when(() => channel.done).thenAnswer((_) => done.future);
      when(() => channel.exitCode).thenReturn(0);
      when(() => channel.channel).thenReturn(sshChannel);
      when(() => channel.write(any())).thenAnswer((_) {});
      when(() => channel.resizeTerminal(any(), any())).thenAnswer((_) {});
      when(() => channel.kill(any())).thenAnswer((_) {});
      when(channel.close).thenAnswer((_) {});
      when(sshChannel.destroy).thenAnswer((_) {});
      when(() => session.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel);

      final process = await startAcpInlineTerminalOverSsh(
        session,
        command: 'echo hi',
        cwd: '/repo',
        columns: 72,
        rows: 12,
      );
      await pumpEventQueue();
      final received = <int>[];
      final sub = process.output.listen(received.addAll);
      await pumpEventQueue();
      expect(utf8.decode(received), 'hello from pty\r\n');

      // Completing channel.done before stdout finishes does not resolve
      // exitStatus prematurely; trailing bytes still arrive first.
      var exitResolved = false;
      final exitFuture = process.exitStatus.then((code) {
        exitResolved = true;
        return code;
      });
      done.complete();
      await pumpEventQueue();
      expect(exitResolved, isFalse);

      stdout.add(Uint8List.fromList(utf8.encode('tail\r\n')));
      await stdout.close();
      expect(await exitFuture, 0);
      expect(utf8.decode(received), 'hello from pty\r\ntail\r\n');

      process
        ..write(utf8.encode('y\n'))
        ..resize(90, 20);
      verify(() => channel.write(any())).called(1);
      verify(() => channel.resizeTerminal(90, 20)).called(1);

      process.stop();
      await pumpEventQueue();
      verify(() => channel.kill(SSHSignal.TERM)).called(1);
      verify(channel.close).called(1);
      verify(sshChannel.destroy).called(1);

      await sub.cancel();
    });

    test(
      'session streams output, forwards typed input, tracks exit, and restarts',
      () async {
        final processes = <_FakeInlineProcess>[];
        final session = AcpInlineTerminalSession(
          id: 'inline-term-1',
          command: 'python3',
          cwd: '/repo',
          fallbackStartDelay: Duration.zero,
          start:
              ({required command, required columns, required rows, cwd}) async {
                final proc = _FakeInlineProcess();
                processes.add(proc);
                return proc;
              },
        );
        addTearDown(session.dispose);

        await pumpEventQueue();
        expect(processes, hasLength(1));
        expect(session.phase, AcpInlineTerminalPhase.running);
        expect(session.isInteractive, isTrue);

        processes.first.emit('>>> ');
        await pumpEventQueue();
        expect(session.plainTextSnapshot(), '>>>');

        session.terminal.textInput('print(42)\r');
        expect(processes.first.writtenText, 'print(42)\r');

        processes.first.exit.complete(0);
        await processes.first.outputController.close();
        await pumpEventQueue();
        expect(session.phase, AcpInlineTerminalPhase.exited);
        expect(session.exitCode, 0);
        expect(session.isInteractive, isFalse);

        // Enable Kitty keyboard mode and leave an unfinished OSC sequence;
        // restart must reset terminal modes and parser state before running.
        session.terminal.write('\x1b[>1u\x1b]0;unterminated');
        expect(session.terminal.kittyKeyboardMode, isTrue);

        // Restart launches a fresh process with clean terminal state.
        unawaited(session.restart());
        await pumpEventQueue();
        expect(processes, hasLength(2));
        expect(session.phase, AcpInlineTerminalPhase.running);
        expect(session.isInteractive, isTrue);
        expect(session.terminal.kittyKeyboardMode, isFalse);
        processes[1].emit('clean');
        await pumpEventQueue();
        expect(session.plainTextSnapshot(), 'clean');

        session.stop();
        expect(processes[1].stopped, isTrue);
        expect(session.phase, AcpInlineTerminalPhase.stopped);
        expect(session.isInteractive, isFalse);
      },
    );

    test('session marks unavailable when start throws', () async {
      final session = AcpInlineTerminalSession(
        id: 'inline-term-err',
        command: 'ls',
        fallbackStartDelay: Duration.zero,
        start:
            ({required command, required columns, required rows, cwd}) async {
              throw StateError('disconnected');
            },
      );
      addTearDown(session.dispose);

      await pumpEventQueue();
      expect(session.phase, AcpInlineTerminalPhase.unavailable);
      expect(session.isActive, isFalse);
    });

    test('registry bounds per-session count and rekeys across setup', () async {
      final registry = AcpInlineTerminalRegistry(
        maxPerSession: 2,
        fallbackStartDelay: Duration.zero,
      );
      addTearDown(registry.dispose);
      final setupKey = _sessionKey(sessionId: '');
      final namedKey = _sessionKey(sessionId: 'named-1');

      final processes = <_FakeInlineProcess>[];
      Future<AcpInlineTerminalProcess> starter({
        required String command,
        required int columns,
        required int rows,
        String? cwd,
      }) async {
        final proc = _FakeInlineProcess();
        processes.add(proc);
        return proc;
      }

      final first = registry.launch(
        sessionKey: setupKey,
        command: 'cmd1',
        start: starter,
      );
      final second = registry.launch(
        sessionKey: setupKey,
        command: 'cmd2',
        start: starter,
      );
      await pumpEventQueue();
      // Finish the first so eviction drops it instead of the active second.
      processes.first.exit.complete(0);
      await pumpEventQueue();

      final third = registry.launch(
        sessionKey: setupKey,
        command: 'cmd3',
        start: starter,
      );
      expect(registry.sessionsFor(setupKey), [second, third]);
      expect(registry.byId(setupKey, first.id), isNull);

      registry.rekey(setupKey, namedKey);
      expect(registry.sessionsFor(setupKey), isEmpty);
      expect(registry.sessionsFor(namedKey), [second, third]);
    });

    test('acpInlineTerminalsProvider disposes entries when a session is removed '
        'and keeps them while detached', () async {
      final key = _sessionKey();
      final now = DateTime(2026);
      final ready = AcpSessionState(
        key: key,
        providerLabel: 'Copilot',
        cwd: '/repo',
        status: AcpConnectionStatus.ready,
        createdAt: now,
        lastActivityAt: now,
      );
      final manager = FakeAcpSessionManager(sessions: [ready]);
      final container = ProviderContainer(
        overrides: [acpSessionManagerProvider.overrideWithValue(manager)],
      );
      addTearDown(() {
        container.dispose();
        manager.dispose();
      });

      final registry = container.read(acpInlineTerminalsProvider);
      final proc = _FakeInlineProcess();
      final terminalSession = registry.launch(
        sessionKey: key,
        command: 'watch',
        start: ({
          required command,
          required columns,
          required rows,
          cwd,
        }) async => proc,
      );
      unawaited(terminalSession.ensureStarted());
      await pumpEventQueue();
      expect(registry.sessionsFor(key), hasLength(1));

      // Detaching keeps the session in manager state and retains its terminals.
      manager.emit(
        AcpSessionManagerState(
          sessions: [ready.copyWith(status: AcpConnectionStatus.detached)],
        ),
      );
      await pumpEventQueue();
      expect(registry.sessionsFor(key), hasLength(1));
      expect(proc.closed, isFalse);

      // Permanently removing the session disposes its terminals and closes PTYs.
      manager.emit(AcpSessionManagerState());
      await Future<void>.delayed(Duration.zero);
      await pumpEventQueue();
      expect(registry.sessionsFor(key), isEmpty);
      expect(proc.closed, isTrue);
    });

    test('acpInlineTerminalsProvider preserves terminals when new-key state '
        'arrives before sessionRekeys', () async {
      final setupKey = _sessionKey(sessionId: '');
      final namedKey = _sessionKey(sessionId: 'named-42');
      final now = DateTime(2026);
      final provisional = AcpSessionState(
        key: setupKey,
        providerLabel: 'Copilot',
        cwd: '/repo',
        status: AcpConnectionStatus.initializing,
        createdAt: now,
        lastActivityAt: now,
      );
      final rekeys = StreamController<AcpSessionRekey>.broadcast();
      final manager = _RekeyableFakeManager(
        sessions: [provisional],
        rekeys: rekeys.stream,
      );
      final container = ProviderContainer(
        overrides: [acpSessionManagerProvider.overrideWithValue(manager)],
      );
      addTearDown(() async {
        container.dispose();
        await manager.dispose();
        await rekeys.close();
      });

      final registry = container.read(acpInlineTerminalsProvider);
      final proc = _FakeInlineProcess();
      final terminalSession = registry.launch(
        sessionKey: setupKey,
        command: 'git status',
        start: ({
          required command,
          required columns,
          required rows,
          cwd,
        }) async => proc,
      );
      unawaited(terminalSession.ensureStarted());
      await pumpEventQueue();

      // Simulate open() publishing the named-key state BEFORE finishOpen()
      // emits sessionRekeys in the same microtask turn.
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            AcpSessionState(
              key: namedKey,
              providerLabel: 'Copilot',
              cwd: '/repo',
              status: AcpConnectionStatus.ready,
              createdAt: now,
              lastActivityAt: now,
            ),
          ],
        ),
      );
      rekeys.add((from: setupKey, to: namedKey));
      await Future<void>.delayed(Duration.zero);
      await pumpEventQueue();

      expect(registry.sessionsFor(setupKey), isEmpty);
      expect(registry.sessionsFor(namedKey), [terminalSession]);
      expect(proc.closed, isFalse);
    });

    test(
      'mergeAcpInlineTerminals preserves chronological anchors and identity',
      () {
        final base = <AcpTimelineEntry>[
          AcpUserPromptEntry(id: 'u1', parts: const [AcpTextPart('first')]),
          const AcpAssistantMessageEntry(id: 'a1', markdown: 'reply 1'),
          AcpUserPromptEntry(id: 'u2', parts: const [AcpTextPart('second')]),
          const AcpUsageEntry(
            id: 'usage',
            usage: AcpUsage(contextUsedTokens: 10),
          ),
        ];
        expect(
          identical(mergeAcpInlineTerminals(base, const []), base),
          isTrue,
        );

        Future<AcpInlineTerminalProcess> noopStart({
          required String command,
          required int columns,
          required int rows,
          String? cwd,
        }) async => _FakeInlineProcess();

        final leading = AcpInlineTerminalSession(
          id: 't0',
          command: 'pwd',
          start: noopStart,
        );
        final afterA1First = AcpInlineTerminalSession(
          id: 't1',
          command: 'git status',
          anchorEntryId: 'a1',
          start: noopStart,
        );
        final afterA1Second = AcpInlineTerminalSession(
          id: 't2',
          command: 'git diff',
          anchorEntryId: 'a1',
          start: noopStart,
        );
        addTearDown(() {
          leading.dispose();
          afterA1First.dispose();
          afterA1Second.dispose();
        });

        final merged = mergeAcpInlineTerminals(base, [
          leading,
          afterA1First,
          afterA1Second,
        ]);
        expect(merged.map((entry) => entry.id).toList(), [
          't0',
          'u1',
          'a1',
          't1',
          't2',
          'u2',
          'usage',
        ]);

        // resolveAcpInlineTerminalAnchorId skips usage, status, and queued prompts.
        final withQueued = <AcpTimelineEntry>[
          ...base,
          AcpUserPromptEntry(
            id: 'q1',
            queued: true,
            parts: const [AcpTextPart('waiting')],
          ),
        ];
        expect(resolveAcpInlineTerminalAnchorId(withQueued), 'u2');
      },
    );
  });
}
