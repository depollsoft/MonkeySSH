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
    test('joins long soft wraps and keeps spaces and hard line breaks', () {
      final tracker = TerminalCommandMarkTracker();
      final terminal = createWiredTerminal(tracker)..resize(32, 16);
      final line = 'abcdefgh ' * 1000;
      terminal.write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07cat report\r\n'
        '\x1b]133;C\x07'
        '$line\r\n\r\n  last  \r\n   \r\n'
        '\x1b]133;D;0\x07',
      );

      final block = tracker.latestCommandBlock()!;
      expect(block.output, '$line\n\n  last  ');
      expect(block.outputLineCount, 3);
      expect(tracker.blockById(block.id)!.output, block.output);
      expect(tracker.commandBlocks().single.output, block.output);
    });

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

    test(
      'no-output command preserves empty output and excludes next prompt input',
      () {
        final tracker = TerminalCommandMarkTracker();
        createWiredTerminal(tracker).write(
          '\x1b]133;A\x07\$ \x1b]133;B\x07true\r\n'
          '\x1b]133;C\x07\x1b]133;D;0\x07'
          '\x1b]133;A\x07\$ \x1b]133;B\x07echo next\r\n'
          '\x1b]133;C\x07next\r\n\x1b]133;D;0\x07',
        );

        final blocks = tracker.commandBlocks();
        expect(blocks, hasLength(2));
        expect(blocks[0].command, 'true');
        expect(blocks[0].output, isEmpty);
        expect(blocks[0].exitCode, 0);
        expect(blocks[1].command, 'echo next');
        expect(blocks[1].output, 'next');
      },
    );

    test('preserves full-width CJK glyphs in captured commands', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07cat 文件.txt\r\n'
        '\x1b]133;C\x07hello\r\n\x1b]133;D;0\x07',
      );

      final blocks = tracker.commandBlocks();
      expect(blocks, hasLength(1));
      expect(blocks.single.command, 'cat 文件.txt');
      expect(blocks.single.output, 'hello');
    });

    test('deduplicates same-row C replay without finalizing running block', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07watch\r\n'
        '\x1b]133;C\x07'
        '\x1b]133;C\x07'
        'streamed line\r\n',
      );

      final blocks = tracker.commandBlocks();
      expect(blocks, hasLength(1));
      expect(blocks.single.isRunning, isTrue);
      expect(blocks.single.output, 'streamed line');
    });

    test('primary 133;P;k=i finalizes previous block while k=c does not', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;P;k=i\x07\$ \x1b]133;B\x07echo first\r\n'
        '\x1b]133;C\x07first\r\n'
        '\x1b]133;P;k=i\x07\$ \x1b]133;B\x07echo second\r\n'
        '\x1b]133;P;k=c\x07> \r\n'
        '\x1b]133;C\x07second\r\n\x1b]133;D;0\x07',
      );

      final blocks = tracker.commandBlocks();
      expect(blocks, hasLength(2));
      expect(blocks[0].isRunning, isFalse);
      expect(blocks[0].output, 'first');
      expect(blocks[1].output, 'second');
    });

    test(
      'tracks idle shell prompt and pending input state for rerun safety',
      () {
        final tracker = TerminalCommandMarkTracker();
        final terminal = createWiredTerminal(tracker)
          ..write(
            '\x1b]133;A\x07\$ \x1b]133;B\x07sleep 1\r\n'
            '\x1b]133;C\x07working\r\n',
          );
        expect(tracker.isAtIdlePrompt, isFalse);
        expect(tracker.hasPendingPromptInput, isFalse);

        terminal.write('\x1b]133;D;0\x07\x1b]133;A\x07\$ \x1b]133;B\x07');
        expect(tracker.isAtIdlePrompt, isTrue);
        expect(tracker.hasPendingPromptInput, isFalse);

        terminal.write('echo draft');
        expect(tracker.isAtIdlePrompt, isTrue);
        expect(tracker.hasPendingPromptInput, isTrue);
        expect(tracker.hasMultilinePendingPromptInput, isFalse);
      },
    );

    test(
      'OSC 633;I right prompt does not hide draft input or trigger false draft',
      () {
        final tracker = TerminalCommandMarkTracker();
        final terminal = createWiredTerminal(tracker)
          ..write(
            '\x1b]633;A\x07\$ \x1b]633;B\x07'
            '${'\x1b[1;70H\x1b]633;H\x07main\x1b]633;I\x07'}'
            '${'\x1b[1;3H'}',
          );
        expect(tracker.isAtIdlePrompt, isTrue);
        expect(tracker.hasPendingPromptInput, isFalse);

        terminal.write('git status');
        expect(tracker.hasPendingPromptInput, isTrue);
      },
    );

    test('detects multiline continuation prompt drafts', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07echo \\\r\n'
        '\x1b]133;P;k=c\x07> \x1b]133;I\x07world',
      );
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isTrue);
      expect(tracker.hasMultilinePendingPromptInput, isTrue);
    });

    test('flags truncated OSC 633;E commands so rerun stays disabled', () {
      final tracker = TerminalCommandMarkTracker();
      final longArg = 'a' * 9000;
      createWiredTerminal(tracker).write(
        '\x1b]633;A\x07\$ \x1b]633;B\x07'
        '${'\x1b]633;E;echo $longArg\x07'}'
        '${'\x1b]633;C\x07out\r\n'}'
        '${'\x1b]633;D;0\x07'}',
      );
      final block = tracker.commandBlocks().single;
      expect(block.isCommandTruncated, isTrue);
      expect(block.command.length, 8192);
    });

    test('blockById resolves fresh output for an active running block', () {
      final tracker = TerminalCommandMarkTracker();
      final terminal = createWiredTerminal(tracker)
        ..write(
          '\x1b]133;A\x07\$ \x1b]133;B\x07tail -f log\r\n'
          '\x1b]133;C\x07line 1\r\n',
        );
      final initial = tracker.commandBlocks().single;
      expect(initial.output, 'line 1');

      terminal.write('line 2\r\n');
      final refreshed = tracker.blockById(initial.id);
      expect(refreshed, isNotNull);
      expect(refreshed!.output, 'line 1\nline 2');

      final lightweight = tracker.commandBlocks(
        includeCommand: false,
        includeOutput: false,
      );
      expect(lightweight.single.output, isEmpty);
      expect(lightweight.single.command, isEmpty);
    });

    test('OSC 133;A;k=c retains primary input anchor even when continuation line is empty', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07echo \\\r\n'
        '\x1b]133;A;k=c\x07> \x1b]133;B\x07',
      );
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isTrue);
      expect(tracker.hasMultilinePendingPromptInput, isTrue);
    });

    test('preserves trailing spaces on hard lines inside semantic multiline commands', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        "\x1b]133;A\x07\$ \x1b]133;B\x07printf '%s' 'left  \r\n"
        "\x1b]133;A;k=c\x07> \x1b]133;B\x07right'\r\n"
        '\x1b]133;C\x07left  \r\nright\r\n'
        '\x1b]133;D;0\x07',
      );
      final block = tracker.commandBlocks().single;
      expect(block.command, "printf '%s' 'left  \nright'");
    });

    test(
      'preserves empty logical lines inside semantic multiline commands',
      () {
        final tracker = TerminalCommandMarkTracker();
        createWiredTerminal(tracker).write(
          "\x1b]133;A\x07\$ \x1b]133;B\x07printf '%s' 'left\r\n"
          '\x1b]133;A;k=c\x07> \x1b]133;B\x07\r\n'
          "\x1b]133;A;k=c\x07> \x1b]133;B\x07right'\r\n"
          '\x1b]133;C\x07left\r\n\r\nright\r\n'
          '\x1b]133;D;0\x07',
        );
        final block = tracker.commandBlocks().single;
        expect(block.command, "printf '%s' 'left\n\nright'");
      },
    );

    test('interleaved iTerm2 SetMark does not prevent D from finalizing running command', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07build\r\n'
        '\x1b]133;C\x07step 1\r\n'
        '\x1b]1337;SetMark\x07step 2\r\n'
        '\x1b]133;D;2\x07',
      );
      final blocks = tracker.commandBlocks();
      expect(blocks, hasLength(2));
      expect(blocks.first.isRunning, isFalse);
      expect(blocks.first.exitCode, 2);
    });

    test('increments generation on reset for pane-switch invalidation', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker);
      final before = tracker.generation;
      tracker.reset();
      expect(tracker.generation, greaterThan(before));
    });

    test('detects typed draft via semantic input tags when CSI K detaches command anchor', () {
      final tracker = TerminalCommandMarkTracker();
      final terminal = createWiredTerminal(tracker)
        ..write('\x1b]133;A\x07\$ \x1b]133;B\x07old draft');
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isTrue);

      // Move back to the command anchor column and erase to end of line.
      // CSI K detaches the command anchor while the prompt anchor survives.
      terminal.write('\r\x1b[2C\x1b[K');
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isFalse);

      // Typing a new draft after CSI K still writes SemanticContent.input.
      terminal.write('new draft');
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isTrue);
    });

    test('detects multiline draft rows below cursor when cursor moves back to empty first line', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker)
        ..write(
          '\x1b]133;A\x07\$ \x1b]133;B\x07\r\n'
          '\x1b]133;A;k=c\x07> \x1b]133;B\x07echo below',
        )
        // Move cursor up to the empty first prompt line.
        ..write('\x1b[1A');
      expect(tracker.isAtIdlePrompt, isTrue);
      expect(tracker.hasPendingPromptInput, isTrue);
      expect(tracker.hasMultilinePendingPromptInput, isTrue);
    });

    test('ignores stray OSC 133;D markers once the latest block is already completed', () {
      final tracker = TerminalCommandMarkTracker();
      createWiredTerminal(tracker).write(
        '\x1b]133;A\x07\$ \x1b]133;B\x07false\r\n'
        '\x1b]133;C\x07\x1b]133;D;1\x07'
        '\x1b]133;A\x07\$ \x1b]133;B\x07\x1b]133;D;0\x07',
      );
      final block = tracker.commandBlocks().single;
      expect(block.isRunning, isFalse);
      expect(block.exitCode, 1);
    });

    test(
      'preserves leading whitespace for HISTCONTROL=ignorespace commands',
      () {
        final tracker = TerminalCommandMarkTracker();
        createWiredTerminal(tracker)
          ..write('\x1b]633;A\x07\$ \x1b]633;B\x07 export TOKEN=secret\r\n')
          ..write('\x1b]633;E; export TOKEN=secret\x07')
          ..write('\x1b]633;C\x07\x1b]633;D;0\x07')
          ..write('\x1b]133;A\x07\$ \x1b]133;B\x07  echo hidden\r\n')
          ..write('\x1b]133;C\x07hidden\r\n\x1b]133;D;0\x07');
        final blocks = tracker.commandBlocks();
        expect(blocks, hasLength(2));
        expect(blocks[0].command, ' export TOKEN=secret');
        expect(blocks[1].command, '  echo hidden');
      },
    );
  });
}
