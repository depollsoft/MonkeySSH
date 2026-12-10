import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/terminal_command_mark_tracker.dart';
import 'package:xterm/xterm.dart';

void main() {
  Terminal createWiredTerminal(TerminalCommandMarkTracker tracker) {
    final terminal = Terminal(maxLines: 500);
    tracker.attach(terminal);
    terminal.onPrivateOSC = (code, args) {
      tracker.handlePrivateOsc(code, args);
    };
    return terminal;
  }

  group('TerminalCommandMarkTracker', () {
    test('extracts command, exit status, cwd, and output from OSC 133', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]633;P;Cwd=/home/dev/app\x07'
        '\x1b]133;A\x07\$ '
        '\x1b]133;B\x07dart test\r\n'
        '\x1b]133;C\x07'
        'Running tests...\r\n'
        'FAILED: expected 1, got 2\r\n'
        '\x1b]133;D;1\x07'
        '\x1b]133;A\x07\$ ',
      );

      expect(tracker.markCount, 1);
      final blocks = tracker.commandBlocks();
      expect(blocks, hasLength(1));
      final block = blocks.single;
      expect(block.command, 'dart test');
      expect(block.output, 'Running tests...\nFAILED: expected 1, got 2');
      expect(block.exitCode, 1);
      expect(block.hasFailed, isTrue);
      expect(block.isRunning, isFalse);
      expect(block.workingDirectory, '/home/dev/app');
    });

    test('prefers decoded OSC 633;E command line when emitted', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker)
        ..write(
          '\x1b]633;A\x07\$ '
          '\x1b]633;B\x07echo hi\r\n'
          r'\x1b]633;E;echo\x20hi\x3b\x20echo\x20bye\x07',
        )
        // Emit real escape bytes for 633;E, C, D.
        ..write('\x1b]633;E;echo hi\\x3b echo bye\x07')
        ..write('\x1b]633;C\x07hi\r\nbye\r\n')
        ..write('\x1b]633;D;0\x07');

      final block = tracker.latestCommandBlock();
      expect(block, isNotNull);
      expect(block!.command, 'echo hi; echo bye');
      expect(block.output, 'hi\nbye');
      expect(block.exitCode, 0);
      expect(block.hasFailed, isFalse);
    });

    test(
      'tracks multiple blocks and supports previousMarkRow and blockAtRow',
      () {
        final tracker = TerminalCommandMarkTracker();
        createWiredTerminal(tracker).write(
          '\x1b]133;A\x07\$ \x1b]133;B\x07echo one\r\n'
          '\x1b]133;C\x07one\r\n'
          '\x1b]133;D;0\x07'
          '\x1b]133;A\x07\$ \x1b]133;B\x07false\r\n'
          '\x1b]133;C\x07err line\r\n'
          '\x1b]133;D;1\x07',
        );

        final blocks = tracker.commandBlocks();
        expect(blocks, hasLength(2));
        expect(blocks[0].command, 'echo one');
        expect(blocks[0].output, 'one');
        expect(blocks[0].exitCode, 0);
        expect(blocks[1].command, 'false');
        expect(blocks[1].output, 'err line');
        expect(blocks[1].exitCode, 1);

        expect(
          tracker.previousMarkRow(blocks[1].outputRow),
          blocks[0].outputRow,
        );
        expect(tracker.blockAtRow(blocks[1].outputRow)?.id, blocks[1].id);
      },
    );

    test('retains iTerm2 SetMark and respects maxRetainedMarks cap', () {
      final tracker = TerminalCommandMarkTracker(maxRetainedMarks: 3);
      final terminal = createWiredTerminal(tracker);

      for (var i = 0; i < 5; i++) {
        terminal.write('\x1b]1337;SetMark\x07line $i\r\n');
      }

      expect(tracker.markCount, 3);
      final blocks = tracker.commandBlocks();
      expect(blocks.every((b) => b.isExplicitSetMark), isTrue);
    });

    test('decodeOsc633CommandLine handles escapes cleanly', () {
      expect(
        decodeOsc633CommandLine(r'git commit -m "a\x3bb" \\ \n\t'),
        'git commit -m "a;b" \\ \n\t',
      );
    });
  });
}
