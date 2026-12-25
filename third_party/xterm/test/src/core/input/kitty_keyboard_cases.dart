import 'package:test/test.dart';
import 'package:xterm/xterm.dart';

void registerKittyKeyboardTests() {
  group('Kitty keyboard protocol', () {
    test('sets, queries, pushes, and pops progressive enhancement flags', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.write('\x1b[=9u');
      expect(terminal.kittyKeyboardFlags, 9);
      expect(terminal.kittyKeyboardMode, isTrue);

      terminal.write('\x1b[?u');
      expect(output, ['\x1b[?9u']);

      terminal.write('\x1b[=2;2u');
      expect(terminal.kittyKeyboardFlags, 11);

      terminal.write('\x1b[=8;3u');
      expect(terminal.kittyKeyboardFlags, 3);

      terminal.write('\x1b[>1u');
      expect(terminal.kittyKeyboardFlags, 1);

      terminal.write('\x1b[>9u');
      expect(terminal.kittyKeyboardFlags, 9);

      terminal.write('\x1b[<u');
      expect(terminal.kittyKeyboardFlags, 1);

      terminal.write('\x1b[<u');
      expect(terminal.kittyKeyboardFlags, 3);

      terminal.write('\x1b[<u');
      expect(terminal.kittyKeyboardFlags, 0);
      expect(terminal.kittyKeyboardMode, isFalse);
    });

    test('maintains separate main and alternate screen flag stacks', () {
      final terminal = Terminal();

      terminal.write('\x1b[>1u');
      expect(terminal.kittyKeyboardFlags, 1);

      terminal.write('\x1b[?1049h');
      expect(terminal.isUsingAltBuffer, isTrue);
      expect(terminal.kittyKeyboardFlags, 0);

      terminal.write('\x1b[>9u');
      expect(terminal.kittyKeyboardFlags, 9);

      terminal.write('\x1b[?1049l');
      expect(terminal.isUsingAltBuffer, isFalse);
      expect(terminal.kittyKeyboardFlags, 1);
    });

    test('uses CSI-u for disambiguated modified text keys', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.keyInput(TerminalKey.keyA, ctrl: true);
      expect(output.removeLast(), '\x01');

      terminal.write('\x1b[>1u');

      expect(terminal.keyInput(TerminalKey.keyA), isFalse);
      expect(output, isEmpty);

      expect(terminal.keyInput(TerminalKey.keyA, ctrl: true), isTrue);
      expect(output.removeLast(), '\x1b[97;5u');

      expect(terminal.keyInput(TerminalKey.keyA, alt: true), isTrue);
      expect(output.removeLast(), '\x1b[97;3u');
    });

    test('keeps bare enter compatible but encodes modified enter', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.write('\x1b[>1u');

      expect(terminal.keyInput(TerminalKey.enter), isTrue);
      expect(output.removeLast(), '\r');

      expect(terminal.keyInput(TerminalKey.enter, shift: true), isTrue);
      expect(output.removeLast(), '\x1b[13;2u');

      expect(terminal.keyInput(TerminalKey.enter, ctrl: true), isTrue);
      expect(output.removeLast(), '\x1b[13;5u');
    });

    test('reports release and repeat events when requested', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.write('\x1b[=3u');

      expect(
        terminal.keyInput(
          TerminalKey.arrowUp,
          type: TerminalKeyEventType.release,
        ),
        isTrue,
      );
      expect(output.removeLast(), '\x1b[1;1:3A');

      expect(
        terminal.keyInput(
          TerminalKey.arrowUp,
          type: TerminalKeyEventType.repeat,
        ),
        isTrue,
      );
      expect(output.removeLast(), '\x1b[1;1:2A');

      expect(
        terminal.keyInput(
          TerminalKey.enter,
          type: TerminalKeyEventType.release,
        ),
        isFalse,
      );

      terminal.write('\x1b[=11u');
      expect(
        terminal.keyInput(
          TerminalKey.enter,
          type: TerminalKeyEventType.release,
        ),
        isTrue,
      );
      expect(output.removeLast(), '\x1b[13;1:3u');
    });

    test('reports modifier and lock keys only when all keys are reported', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      const keys = [
        TerminalKey.controlLeft,
        TerminalKey.shiftRight,
        TerminalKey.altLeft,
        TerminalKey.metaRight,
        TerminalKey.capsLock,
        TerminalKey.numLock,
        TerminalKey.scrollLock,
      ];

      terminal.write('\x1b[=7u');
      for (final key in keys) {
        for (final type in TerminalKeyEventType.values) {
          expect(terminal.keyInput(key, type: type), isFalse, reason: '$key');
        }
      }
      expect(output, isEmpty);

      terminal.write('\x1b[=8u');
      for (final key in keys) {
        expect(terminal.keyInput(key), isTrue, reason: '$key');
      }
      expect(output.first, '\x1b[57442u');
    });

    test('reports the text a key typed', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      terminal.write('\x1b[=26u');

      terminal.keyInput(TerminalKey.keyA);
      expect(output.removeLast(), '\x1b[97;1;97u');
      terminal.keyInput(TerminalKey.keyA, shift: true);
      expect(output.removeLast(), '\x1b[97;2;65u');
      terminal.keyInput(TerminalKey.digit7, shift: true);
      expect(output.removeLast(), '\x1b[55;2;38u');
      terminal.keyInput(TerminalKey.space, shift: true);
      expect(output.removeLast(), '\x1b[32;2;32u');

      // The keyboard layout and Caps Lock decide what the key typed.
      terminal.keyInput(TerminalKey.digit7, shift: true, character: '/');
      expect(output.removeLast(), '\x1b[55;2;47u');
      terminal.keyInput(TerminalKey.keyA, character: 'A');
      expect(output.removeLast(), '\x1b[97;1;65u');

      // Neither a chord nor a release types anything.
      terminal.keyInput(TerminalKey.keyA, ctrl: true, character: 'a');
      expect(output.removeLast(), '\x1b[97;5u');
      terminal.keyInput(TerminalKey.keyA, type: TerminalKeyEventType.release);
      expect(output.removeLast(), '\x1b[97;1:3u');
    });

    test('treats a character typed with AltGr as text', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      bool press(String? character, {bool shift = false}) => terminal.keyInput(
            TerminalKey.keyQ,
            ctrl: true,
            alt: true,
            shift: shift,
            character: character,
          );

      // Windows reports AltGr+Q on a German keyboard as Ctrl+Alt+Q.
      terminal.write('\x1b[=26u');
      expect(press('@'), isTrue);
      expect(output.removeLast(), '\x1b[113;1;64u');

      // Without its text, the key still differs from a plain Q.
      terminal.write('\x1b[=8u');
      expect(press('@'), isTrue);
      expect(output.removeLast(), '\x1b[113;7u');

      // Without all keys reported, the character arrives as text input.
      for (final flags in [0, 1]) {
        terminal.write('\x1b[=${flags}u');
        expect(press('@'), isFalse);
        expect(
          terminal.keyInput(
            TerminalKey.space,
            ctrl: true,
            alt: true,
            character: '\u00a0',
          ),
          isFalse,
        );
        expect(output, isEmpty);
      }

      // A shortcut stays a shortcut, whatever the platform calls its text.
      for (final character in [null, 'q', 'Q', '\x11']) {
        expect(press(character), isTrue);
        expect(output.removeLast(), '\x1b[113;7u', reason: '$character');
      }
    });

    test('reports the shifted key only while Shift is held', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);
      terminal.write('\x1b[=5u');

      terminal.keyInput(TerminalKey.keyA, ctrl: true);
      expect(output.removeLast(), '\x1b[97;5u');
      terminal.keyInput(TerminalKey.keyA, ctrl: true, shift: true);
      expect(output.removeLast(), '\x1b[97:65;6u');
    });

    test('reports text input as associated codepoints when requested', () {
      final output = <String>[];
      final terminal = Terminal(onOutput: output.add);

      terminal.write('\x1b[=24u');
      terminal.textInput('é');

      expect(output, ['\x1b[0;;233u']);
    });
  });
}
