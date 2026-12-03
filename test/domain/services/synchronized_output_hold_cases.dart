import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:xterm/xterm.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

const _begin = '\x1b[?2026h';
const _end = '\x1b[?2026l';

/// One Codex-style inline frame: erase the viewport rows from the composer
/// row down, then redraw the composer, all inside one 2026 transaction.
const _eraseComposer = '$_begin\x1b[6;1H\x1b[J';
const _drawComposer = '\x1b[6;1H> composer$_end';

/// One real Codex 0.155 inline-viewport frame captured through MonkeyMux on a
/// 69x55 client: erase from the viewport top (row 15) to the end of the
/// screen, then redraw the composer (`›` on row 17) and the status line.
const _codexFrame =
    '\x1b[?2026h\x1b[15;1H\x1b[J\x1b[15;2H\x1b[0m\x1b[49m\x1b[K\x1b[16;2H\x1b[0m\x1b[49m\x1b[K\x1b[17;27H\x1b[0m\x1b[49m\x1b[K\x1b[18;2H\x1b[0m\x1b[49m\x1b[K\x1b[15;1H \x1b[16;1H \x1b[17;1H\x1b[1m›\x1b[22m \x1b[2mAsk Codex to do anything\x1b[18;1H\x1b[22m \x1b[19;1H  \x1b[38;2;246;226;183;49mgpt-6-astra high\x1b[2m\x1b[39;49m · \x1b[22m\x1b[38;2;171;223;167;49m~/Code/MonkeySSH.worktrees/codex-composer-flick…\x1b[39m\x1b[49m\x1b[0m\x1b[15;1H\x1b[0 q\x1b[15;1H \x1b[39m\x1b[49m\x1b[0m\x1b[17;3H\x1b[?25h\x1b[?2026l';

String _row(Terminal terminal, int index) =>
    terminal.buffer.lines[index].toString().trimRight();

bool _showsCodexComposer(Terminal terminal) =>
    Iterable<int>.generate(terminal.viewHeight)
        .any((index) => _row(terminal, index).contains('›'));

/// Registers tests from synchronized_output_hold_test.dart.
void registerDomainServicesSynchronizedOutputHoldTests() {
  group('synchronized_output_hold', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    registerFallbackValue(const SSHPtyConfig());
    registerFallbackValue(Uint8List(0));

    group('splitSynchronizedOutputHold', () {
      test('resuming a hold matches scanning the joined input afresh', () {
        const cases = [
          (
            'a$_begin\x1b[2Jb',
            'c$_end'
                'd',
          ),
          (
            'a$_begin\x1b[2Jb',
            'c\x1b[?9002h'
                'd$_end',
          ),
          (
            'text\x1b[?20',
            '26h\x1b[2J$_end'
                'tail',
          ),
          (
            'text\x1b[?2',
            '5h'
                'tail',
          ),
          (
            'a$_begin\x1b[2Jb\x1b',
            '[?2026l'
                'tail',
          ),
        ];
        for (final (first, second) in cases) {
          final held = splitSynchronizedOutputHold(first);
          expect(held.hold, isNotEmpty, reason: first);
          final resumed = splitSynchronizedOutputHold(
            held.hold + second,
            resume: held.resume,
          );
          final fresh = splitSynchronizedOutputHold(held.hold + second);
          expect(resumed.apply, fresh.apply, reason: '$first | $second');
          expect(resumed.hold, fresh.hold, reason: '$first | $second');
        }
      });

      test('passes plain output straight through', () {
        final split = splitSynchronizedOutputHold('hello\x1b[?25l');
        expect(split.apply, 'hello\x1b[?25l');
        expect(split.hold, isEmpty);
      });

      test('withholds an open transaction from its begin marker', () {
        final split = splitSynchronizedOutputHold('before$_eraseComposer');
        expect(split.apply, 'before');
        expect(split.hold, _eraseComposer);
      });

      test('applies a closed transaction and holds the next open one', () {
        // Codex writes the next frame's begin marker right after the previous
        // end marker; the completed frame must apply now, not wait for the
        // following frame to finish.
        final split = splitSynchronizedOutputHold(
          '$_eraseComposer$_drawComposer${_begin}next',
        );
        expect(split.apply, '$_eraseComposer$_drawComposer');
        expect(split.hold, '${_begin}next');
      });

      test('treats MonkeyMux mode 9002 the same way', () {
        final split = splitSynchronizedOutputHold('a\x1b[?9002h\x1b[2Jb');
        expect(split.apply, 'a');
        expect(split.hold, '\x1b[?9002h\x1b[2Jb');
        expect(
          splitSynchronizedOutputHold('\x1b[?9002h\x1b[2Jb\x1b[?9002l').hold,
          isEmpty,
        );
      });

      test('keeps an outer 9002 open across an inner closed 2026 frame', () {
        final split = splitSynchronizedOutputHold(
          'x\x1b[?9002h$_eraseComposer$_drawComposer',
        );
        expect(split.apply, 'x');
        expect(split.hold, '\x1b[?9002h$_eraseComposer$_drawComposer');
      });

      test('withholds a trailing fragment of a begin marker', () {
        for (final fragment in [
          '\x1b',
          '\x1b[',
          '\x1b[?',
          '\x1b[?2',
          '\x1b[?2026',
        ]) {
          final split = splitSynchronizedOutputHold('text$fragment');
          expect(split.apply, 'text', reason: 'fragment ${fragment.length}');
          expect(split.hold, fragment, reason: 'fragment ${fragment.length}');
        }
        // A tail that cannot become a marker is not withheld.
        expect(splitSynchronizedOutputHold('text\x1b[?25').hold, isEmpty);
        expect(splitSynchronizedOutputHold('text\x1b]0;t').hold, isEmpty);
      });

      test('recognises multi-parameter private-mode sequences', () {
        // The vendored parser applies every parameter of CSI ? Pm h/l, so the
        // runtime must too.
        final split = splitSynchronizedOutputHold('a\x1b[?25;2026h\x1b[2Jb');
        expect(split.apply, 'a');
        expect(split.hold, '\x1b[?25;2026h\x1b[2Jb');
        expect(
          splitSynchronizedOutputHold('\x1b[?25;2026h\x1b[2Jb\x1b[?2026;25l')
              .hold,
          isEmpty,
        );
        // Other private modes never start a hold.
        expect(splitSynchronizedOutputHold('\x1b[?25;1049h').hold, isEmpty);
        // Not a set/reset at all: CSI ? Ps $ p (DECRQM) and CSI ? Ps ; Ps c.
        expect(splitSynchronizedOutputHold('\x1b[?2026\$p').hold, isEmpty);
        expect(splitSynchronizedOutputHold('\x1b[?2026;1c').hold, isEmpty);
      });

      test('holds overlapping transactions until both modes are reset', () {
        const overlap = '\x1b[?2026herase\x1b[?9002hdraw\x1b[?2026lmore';
        final split = splitSynchronizedOutputHold('x$overlap');
        expect(split.apply, 'x');
        expect(split.hold, overlap);
        expect(
          splitSynchronizedOutputHold('x$overlap\x1b[?9002l').hold,
          isEmpty,
        );

        // A hold covers everything from the first opening sequence, including
        // a nested transaction that closed on its own.
        const nested = '\x1b[?9002hA\x1b[?2026hB\x1b[?2026lC';
        expect(splitSynchronizedOutputHold(nested).hold, nested);
      });

      test('withholds an incomplete private-mode sequence that could open', () {
        for (final fragment in [
          '\x1b[?25;',
          '\x1b[?25;20',
          '\x1b[?9',
          '\x1b[?2026;25',
        ]) {
          final split = splitSynchronizedOutputHold('text$fragment');
          expect(split.hold, fragment, reason: fragment);
        }
        // Parameters that can no longer name 2026 or 9002 are not withheld.
        expect(splitSynchronizedOutputHold('text\x1b[?25;1').hold, isEmpty);
        expect(splitSynchronizedOutputHold('text\x1b[?20261').hold, isEmpty);
      });

      test('gives up holding past the size cap', () {
        final body = 'x' * (maxSynchronizedOutputHoldChars + 1);
        final split = splitSynchronizedOutputHold('$_begin$body');
        expect(split.hold, isEmpty);
        expect(split.apply.length, _begin.length + body.length);
      });

      test('handles empty input', () {
        final split = splitSynchronizedOutputHold('');
        expect(split.apply, isEmpty);
        expect(split.hold, isEmpty);
      });
    });

    group('SynchronizedOutputHoldBuffer', () {
      test('matches splitSynchronizedOutputHold across chunked streams', () {
        final inputs = [
          'before$_eraseComposer$_drawComposer${_begin}next${_end}after',
          'x\x1b[?9002h$_eraseComposer$_drawComposer\x1b[?9002ldone',
          'prefix$_codexFrame$_codexFrame',
          'a\x1b[?25;2026h\x1b[2Jb\x1b[?2026;25lc',
          'text\x1b[?25hnormal',
        ];
        for (final full in inputs) {
          for (final chunkSize in [1, 2, 3, 7, 19]) {
            final buffer = SynchronizedOutputHoldBuffer();
            final emitted = StringBuffer();
            for (var i = 0; i < full.length; i += chunkSize) {
              final end = (i + chunkSize < full.length)
                  ? i + chunkSize
                  : full.length;
              emitted.write(buffer.add(full.substring(i, end)));
            }
            final expected = splitSynchronizedOutputHold(full);
            expect(
              emitted.toString(),
              expected.apply,
              reason: 'apply mismatch for chunkSize=$chunkSize',
            );
            expect(
              buffer.takeAll(),
              expected.hold,
              reason: 'hold mismatch for chunkSize=$chunkSize',
            );
            expect(buffer.isEmpty, isTrue);
          }
        }
      });

      test('flushes held data when incremental adds exceed the size cap', () {
        final buffer = SynchronizedOutputHoldBuffer();
        expect(buffer.add('lead$_begin'), 'lead');
        expect(buffer.isNotEmpty, isTrue);

        final chunk = 'x' * 4096;
        final applied = StringBuffer();
        while (buffer.isNotEmpty) {
          applied.write(buffer.add(chunk));
        }

        expect(applied.length, greaterThan(maxSynchronizedOutputHoldChars));
        expect(applied.toString(), startsWith(_begin));
        // After cap overflow, subsequent plain text passes straight through.
        expect(buffer.add('after'), 'after');
        expect(buffer.isEmpty, isTrue);
      });

      test('clear discards held text and resets open mode state', () {
        final buffer = SynchronizedOutputHoldBuffer();
        expect(buffer.add('a${_begin}body'), 'a');
        expect(buffer.isNotEmpty, isTrue);
        buffer.clear();
        expect(buffer.isEmpty, isTrue);
        expect(buffer.add('plain'), 'plain');
      });
    });

    group('session runtime synchronized output', () {
      late MockSshClient client;
      late MockSessionWithChannel shell;
      late StreamController<Uint8List> stdout;
      late SshSession session;
      late Terminal terminal;
      late int notifications;

      Future<void> feed(String data) async {
        stdout.add(Uint8List.fromList(utf8.encode(data)));
        await pumpEventQueue();
      }

      Future<void> start() async {
        client = MockSshClient();
        shell = MockSessionWithChannel();
        stdout = StreamController<Uint8List>();
        when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => stdout.stream);
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Completer<void>().future);
        when(() => shell.write(any())).thenAnswer((_) {});
        when(shell.close).thenAnswer((_) {});
        session =
            SshSession(
                connectionId: 2026,
                hostId: 1,
                client: client,
                config: const SshConnectionConfig(
                  hostname: 'example.com',
                  port: 22,
                  username: 'tester',
                ),
              )
              // Let a chunk without an escape introducer (which does not bypass the
              // output coalescer) reach the parser on the next event-queue turn.
              ..debugTerminalOutputFlushInterval = Duration.zero;
        terminal = session.getOrCreateTerminal()..resize(40, 6);
        notifications = 0;
        terminal.addListener(() => notifications++);
        await session.getShell(requestPty: false, command: 'codex');
        // Seed a settled frame with the composer on the last row.
        await feed('$_begin\x1b[1;1Htranscript$_drawComposer');
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);
      }

      Future<void> stop() async {
        await session.closeShell(waitForStreams: false);
        if (!stdout.isClosed) {
          await stdout.close();
        }
      }

      test('applies a frame split across chunks atomically', () async {
        await start();
        addTearDown(stop);

        // The erase half arrives alone, as SSH chunking routinely delivers it.
        // Nothing may be applied or painted: the composer must still be there.
        await feed(_eraseComposer);
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);

        await feed(_drawComposer);
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 2);
      });

      test(
        'applies a completed frame even when the next one is open',
        () async {
          await start();
          addTearDown(stop);

          await feed(
            '$_eraseComposer\x1b[6;1H> typed$_end$_begin\x1b[6;1H\x1b[J',
          );
          expect(_row(terminal, 5), '> typed');
          expect(notifications, 2);

          await feed('\x1b[6;1H> typed more$_end');
          expect(_row(terminal, 5), '> typed more');
          expect(notifications, 3);
        },
      );

      test('a lost end marker is flushed by the watchdog', () async {
        await start();
        addTearDown(stop);

        await feed(_eraseComposer);
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);

        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);

        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(_row(terminal, 5), isEmpty);
        expect(notifications, 2);

        // Output after the flush keeps flowing normally.
        await feed(_drawComposer);
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 3);
      });

      test('a lost 9002 end marker cannot freeze the view', () async {
        await start();
        addTearDown(stop);

        // The server's redraw arrives with its begin marker only; the watchdog
        // applies it and must also release the core 9002 repaint hold, or every
        // later repaint would stay suppressed.
        await feed('\x1b[?9002h\x1b[6;1H\x1b[2Kredraw');
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);

        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(_row(terminal, 5), 'redraw');
        expect(notifications, 2);

        await feed('\x1b[6;1H\x1b[2Kafter');
        expect(_row(terminal, 5), 'after');
        expect(notifications, 3);
      });

      test('a multi-parameter begin marker is held like a plain one', () async {
        await start();
        addTearDown(stop);

        await feed('\x1b[?25;2026h\x1b[6;1H\x1b[J');
        expect(_row(terminal, 5), '> composer');
        expect(notifications, 1);

        await feed('\x1b[6;1H> next\x1b[?2026;25l');
        expect(_row(terminal, 5), '> next');
        expect(notifications, 2);
      });

      test('closing the shell applies a withheld frame', () async {
        await start();

        await feed(_eraseComposer);
        expect(_row(terminal, 5), '> composer');

        await session.closeShell(waitForStreams: false);
        await stdout.close();
        expect(_row(terminal, 5), isEmpty);
      });

      test('a real Codex frame survives every chunk split', () async {
        await start();
        addTearDown(stop);
        terminal.resize(69, 55);
        await feed(_codexFrame);
        expect(_showsCodexComposer(terminal), isTrue);

        // SSH delivers a frame split at an arbitrary byte. Whatever the split,
        // the erased half must never be visible on its own.
        for (var split = 1; split < _codexFrame.length; split += 5) {
          final before = notifications;
          await feed(_codexFrame.substring(0, split));
          expect(
            _showsCodexComposer(terminal),
            isTrue,
            reason: 'composer erased after first chunk of split $split',
          );
          expect(
            notifications,
            before,
            reason: 'repainted mid-frame at $split',
          );
          await feed(_codexFrame.substring(split));
          expect(
            _showsCodexComposer(terminal),
            isTrue,
            reason: 'composer missing after split $split',
          );
          expect(notifications, before + 1, reason: 'no repaint at $split');
        }
      });

      test('reports DEC 2026 as supported', () async {
        await start();
        addTearDown(stop);
        final writes = <String>[];
        when(() => shell.write(any())).thenAnswer((invocation) {
          writes.add(
            utf8.decode(invocation.positionalArguments.single as List<int>),
          );
        });

        await feed('\x1b[?2026\$p');
        expect(writes, ['\x1b[?2026;2\$y']);

        // A query inside an open transaction is answered once the frame is
        // applied, not while its bytes are withheld, and it reports the mode as
        // it stood at the query's own position: set.
        await feed('$_begin\x1b[?2026\$p');
        expect(writes, hasLength(1));
        await feed(_end);
        expect(writes, ['\x1b[?2026;2\$y', '\x1b[?2026;1\$y']);

        // The same holds for a query that arrives in one chunk with both markers.
        await feed('$_begin\x1b[?2026\$p$_end\x1b[?2026\$p');
        expect(writes.sublist(2), ['\x1b[?2026;1\$y', '\x1b[?2026;2\$y']);
      });
    });
  });
}
