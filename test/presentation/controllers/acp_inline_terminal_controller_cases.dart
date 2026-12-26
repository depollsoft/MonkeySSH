// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart' show AcpPromptResult;
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/services/acp_inline_transcript_store.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_inline_terminal_controller.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_search.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../support/fake_acp_session_manager.dart';
import '../../support/memory_settings_service.dart';

final class _RekeyableFakeManager extends FakeAcpSessionManager {
  _RekeyableFakeManager({required super.sessions, required this.rekeys});

  final Stream<AcpSessionRekey> rekeys;

  @override
  Stream<AcpSessionRekey> get sessionRekeys => rekeys;
}

final class _TranscriptManager extends FakeAcpSessionManager {
  bool tracked = true;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    if (!tracked) throw StateError('Session no longer tracked');
    return super.prompt(key, content, onQueued: onQueued);
  }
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

ProviderContainer _terminalContainer(FakeAcpSessionManager manager) {
  final store = AcpInlineTranscriptStore(
    MemorySettingsService(),
    SecretEncryptionService.forTesting(),
  );
  return ProviderContainer(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      acpInlineTranscriptStoreProvider.overrideWithValue(store),
    ],
  );
}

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

    group('terminal transcript history', () {
      late SettingsService settings;
      late SecretEncryptionService secrets;
      late AcpInlineTranscriptStore store;
      late _TranscriptManager manager;
      late AcpInlineTerminalRegistry registry;
      late List<_FakeInlineProcess> processes;
      final key = _sessionKey();
      final base = <AcpTimelineEntry>[
        AcpUserPromptEntry(id: 'local', parts: const [AcpTextPart('check')]),
        const AcpAssistantMessageEntry(id: 'msg-1', markdown: 'first reply'),
      ];

      AcpInlineTerminalRegistry open() => AcpInlineTerminalRegistry(
        store: store,
        manager: manager,
        fallbackStartDelay: Duration.zero,
      );

      setUp(() {
        settings = MemorySettingsService();
        secrets = SecretEncryptionService.forTesting();
        store = AcpInlineTranscriptStore(settings, secrets);
        manager = _TranscriptManager();
        processes = [];
        registry = open();
      });

      tearDown(() async {
        registry.dispose();
        await store.read(key); // Drain any last in-flight checkpoint.
        await manager.dispose();
      });

      Future<AcpInlineTerminalSession> launch({
        required bool share,
        AcpSessionKey? session,
        String command = 'run tests',
      }) async {
        final terminal = registry.launch(
          sessionKey: session ?? key,
          entries: base,
          command: command,
          cwd: '/project',
          sendToAgent: share,
          start:
              ({required command, required columns, required rows, cwd}) async {
                final process = _FakeInlineProcess();
                processes.add(process);
                return process;
              },
        );
        await pumpEventQueue();
        return terminal;
      }

      Future<void> finish(String output, {int status = 0}) async {
        final process = processes.last
          ..emit(output)
          ..exit.complete(status);
        await process.outputController.close();
        await pumpEventQueue();
      }

      test(
        'restores encrypted runs in launch order when the same window reopens '
        'and folds only the matching dispatched echo',
        () async {
          final shared = await launch(share: true);
          await finish('\x1b[31mfailed\x1b[0m\r\n  details 🐒', status: 7);
          final local = await launch(share: false, command: 'show private');
          await finish('private text');
          expect(manager.sentPromptKeys, [key]);
          final text =
              (manager.sentPrompts.single.single as AcpTextContent).text;
          expect(text, contains('exit code 7'));
          expect(text, contains('failed\n  details 🐒'));
          expect(text, isNot(contains('\x1b')));
          expect(text, isNot(contains('private')));
          final records = await store.read(key);
          expect(records, hasLength(2));
          final rows = await settings.getStringsWithPrefix(
            SettingKeys.acpInlineTranscriptPrefix,
          );
          expect(rows.values.every(secrets.isEncryptedValue), isTrue);
          registry.dispose();
          store = AcpInlineTranscriptStore(settings, secrets);
          registry = open();
          await registry.restore(key);
          await registry.restore(key);
          final runs = registry.sessionsFor(key);
          expect(runs.map((item) => item.id), [shared.id, local.id]);
          expect(runs.first.exitCode, 7);
          expect(runs.first.delivery, AcpTranscriptDelivery.sent);
          expect(runs.first.plainTextSnapshot(), 'failed\n  details 🐒');
          expect(runs.last.plainTextSnapshot(), 'private text');
          expect(runs.last.sendToAgent, isFalse);
          expect(runs.last.cwd, '/project');
          expect(runs.last.isInteractive, isFalse);
          await runs.first.ensureStarted();
          await pumpEventQueue();
          expect(manager.sentPrompts, hasLength(1));
          expect(processes, hasLength(2));
          final replay = <AcpTimelineEntry>[
            const AcpAssistantMessageEntry(id: 'msg-0', markdown: 'earlier'),
            AcpUserPromptEntry(
              id: 'msg-1',
              parts: const [AcpTextPart('check')],
            ),
            const AcpAssistantMessageEntry(
              id: 'msg-2',
              markdown: 'first reply',
            ),
            AcpUserPromptEntry(id: 'echo', parts: [AcpTextPart(text)]),
            const AcpAssistantMessageEntry(id: 'msg-4', markdown: 'later'),
            AcpUserPromptEntry(
              id: 'waiting',
              parts: [AcpTextPart(text)],
              queued: true,
            ),
          ];
          final merged = mergeAcpInlineTerminals(replay, runs);
          expect(
            AcpTranscriptSearchIndex()
                .search(merged, 'private text')
                .matches
                .single
                .entryIndex,
            4,
          );
          expect(merged.map((e) => e.id), [
            'msg-0',
            'msg-1',
            'msg-2',
            shared.id,
            local.id,
            'msg-4',
            'waiting',
          ]);
          expect(await store.read(_sessionKey(sessionId: 'other')), isEmpty);
          await store.forgetHost(key.hostId);
          expect(
            await settings.getKeysWithPrefix(
              SettingKeys.acpInlineTranscriptPrefix,
            ),
            isEmpty,
          );
        },
      );

      test(
        'bridges reusing a session id keep reads and deletions independent',
        () async {
          final other = AcpSessionKey.of(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: 'independent',
            acpSessionId: key.acpSessionId,
          );
          await launch(share: false);
          await finish('first private output');
          expect(await store.read(other), isEmpty);
          registry.rekey(key, other);
          expect(registry.sessionsFor(other), isEmpty);
          await launch(share: false, session: other);
          await finish('other private output');
          registry.dispose();
          registry = open();
          await registry.restore(other);
          expect(
            registry.sessionsFor(other).single.plainTextSnapshot(),
            'other private output',
          );
          await registry.forgetSession(other);
          await registry.restore(key);
          expect(
            registry.sessionsFor(key).single.plainTextSnapshot(),
            'first private output',
          );
          expect(await store.read(other), isEmpty);
        },
      );

      test(
        'a restored viewport retains the whole snapshot through narrow reflow',
        () async {
          final live = await launch(share: false);
          expect(live.terminal.maxLines, 2000);
          final lines = List.generate(1500, (i) => 'row-$i'.padRight(42, 'x'));
          await finish(lines.join('\r\n'));
          registry.disposeSession(key);
          await registry.restore(key);
          final view = registry.sessionsFor(key).single.terminal
            ..resize(30, 14);
          // Inspect real rendered rows, not the separate copy/search snapshot.
          expect(view.buffer.lines[0].getText(), startsWith('row-0x'));
          expect(view.buffer.lines.length, greaterThanOrEqualTo(3000));
          view.resize(80, 14);
          expect(view.buffer.lines[0].getText(), lines.first);
          expect(view.buffer.lines[1499].getText(), lines.last);
        },
      );

      test('missing anchor folds one dispatched echo even before the fallback '
          'position, leaving repeated and queued prompts visible', () async {
        final run = await launch(share: true);
        await finish('result');
        final text = (manager.sentPrompts.single.single as AcpTextContent).text;
        registry.disposeSession(key);
        await registry.restore(key);
        final runs = registry.sessionsFor(key);
        AcpUserPromptEntry prompt(String id, {bool queued = false}) =>
            AcpUserPromptEntry(
              id: id,
              parts: [AcpTextPart(text)],
              queued: queued,
            );
        expect(
          mergeAcpInlineTerminals([prompt('echo')], runs).map((e) => e.id),
          [run.id],
        );
        final replay = [
          prompt('echo'),
          const AcpAssistantMessageEntry(id: 'reply', markdown: 'got it'),
          prompt('repeated'),
          prompt('waiting', queued: true),
        ];
        expect(mergeAcpInlineTerminals(replay, runs).map((e) => e.id), [
          run.id,
          'reply',
          'repeated',
          'waiting',
        ]);
      });

      test(
        'interrupted commands reopen inert with their last checkpoint',
        () async {
          await launch(share: true, session: _sessionKey(sessionId: ''));
          registry.rekey(_sessionKey(sessionId: ''), key);
          processes.single.emit('partial');
          await pumpEventQueue();
          registry
            ..checkpoint()
            ..disposeSession(key);
          await registry.restore(key);
          final run = registry.sessionsFor(key).single;
          expect(run.phase, AcpInlineTerminalPhase.stopped);
          expect(run.plainTextSnapshot(), 'partial');
          expect(processes.single.closed, isTrue);
          expect(manager.sentPrompts, isEmpty);
        },
      );

      test(
        'a fresh launch during a read survives, and deletion erases both',
        () async {
          final first = await launch(share: false);
          await finish('earlier');
          registry.disposeSession(key);
          final loading = registry.restore(key);
          final second = await launch(share: false);
          await finish('later');
          await loading;
          expect(registry.sessionsFor(key).map((item) => item.id), [
            first.id,
            second.id,
          ]);
          await registry.forgetSession(key);
          await registry.restore(key);
          expect(registry.sessionsFor(key), isEmpty);
          expect(await store.read(key), isEmpty);
        },
      );

      test(
        'output stays with the original chat when a different session opens',
        () async {
          final other = _sessionKey(sessionId: 'other');
          await launch(share: true);
          registry.rekey(key, other);
          await finish('belongs to the first chat');
          expect(manager.sentPromptKeys, [key]);
          expect(registry.sessionsFor(other), isEmpty);
          expect(await store.read(other), isEmpty);
        },
      );

      test('large transcripts keep a marked Unicode-safe tail', () async {
        final terminal = await launch(share: true);
        await finish('${'line of output 🐒 ' * 4000}last line');
        final text = (manager.sentPrompts.single.single as AcpTextContent).text;
        expect(text, contains('[Earlier output trimmed]'));
        expect(text, endsWith('last line'));
        expect(text, isNot(contains('\uFFFD')));
        expect(
          terminal.toTimelineEntry().output!.length,
          lessThanOrEqualTo(64 * 1024),
        );
        expect(
          (await store.read(key)).single['output'],
          terminal.toTimelineEntry().output,
        );
      });

      test(
        'a synchronous failure before submission allows retry after reconnect',
        () async {
          final run = await launch(share: true);
          manager.tracked = false;
          await finish('send this later');
          expect(run.delivery, AcpTranscriptDelivery.failed);
          expect(manager.sentPrompts, isEmpty);
          registry.disposeSession(key);
          await registry.restore(key);
          manager.tracked = true;
          final restored = registry.sessionsFor(key).single..retrySend();
          await pumpEventQueue();
          expect(restored.delivery, AcpTranscriptDelivery.sent);
          expect(manager.sentPromptKeys, [key]);
          expect(processes, hasLength(1));
        },
      );

      test(
        'a transcript still queued on the host cannot be sent twice',
        () async {
          manager.promptError = const AcpPromptStaysQueuedException();
          final run = await launch(share: true);
          await finish('host queued');
          expect(run.delivery, AcpTranscriptDelivery.unconfirmed);
          run.retrySend();
          expect(manager.sentPromptKeys, [key]);
          expect((await store.read(key)).single['delivery'], 'unconfirmed');
        },
      );

      test('a changed streaming predecessor preserves shared and chat-only run order', () async {
        final shared = await launch(share: true);
        await finish('shared');
        final local = await launch(share: false);
        await finish('private');
        final text = (manager.sentPrompts.single.single as AcpTextContent).text;
        registry.disposeSession(key);
        await registry.restore(key);
        final replay = [
          base.first,
          const AcpAssistantMessageEntry(
            id: 'msg-1',
            markdown: 'first reply completed',
          ),
          AcpUserPromptEntry(id: 'echo', parts: [AcpTextPart(text)]),
          const AcpAssistantMessageEntry(id: 'reply', markdown: 'next'),
        ];
        final merged = mergeAcpInlineTerminals(
          replay,
          registry.sessionsFor(key),
        );
        expect(merged.map((e) => e.id), [
          'local',
          'msg-1',
          shared.id,
          local.id,
          'reply',
        ]);
      });

      test(
        'a refusal retries just the transcript, never the process',
        () async {
          manager.promptError = const AcpPromptQueueFullException();
          final run = await launch(share: true);
          await finish('');
          expect(run.delivery, AcpTranscriptDelivery.failed);
          manager.promptError = null;
          run
            ..retrySend()
            ..retrySend();
          await pumpEventQueue();
          expect(run.delivery, AcpTranscriptDelivery.sent);
          expect(processes, hasLength(1));
          expect(manager.sentPrompts, hasLength(2));
          expect(
            (manager.sentPrompts.last.single as AcpTextContent).text,
            contains('(no output)'),
          );
        },
      );

      test(
        'stop cancels sharing and a setup rekey targets the named chat',
        () async {
          final stopped = await launch(share: true);
          stopped.stop();
          expect(stopped.delivery, AcpTranscriptDelivery.none);
          final setup = _sessionKey(sessionId: '');
          await launch(share: true, session: setup);
          registry.rekey(setup, key);
          await finish('done');
          expect(manager.sentPromptKeys, [key]);
        },
      );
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
      final container = _terminalContainer(manager);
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
      final container = _terminalContainer(manager);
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

        final withQueued = <AcpTimelineEntry>[
          ...base,
          AcpUserPromptEntry(
            id: 'q1',
            queued: true,
            parts: const [AcpTextPart('waiting')],
          ),
        ];
        final registry = AcpInlineTerminalRegistry();
        addTearDown(registry.dispose);
        final launched = registry.launch(
          sessionKey: _sessionKey(),
          command: 'ls',
          start: noopStart,
          entries: withQueued,
        );
        expect(launched.anchorEntryId, 'u2');
      },
    );
  });
}
