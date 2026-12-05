import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/terminal_transcript.dart';

/// Registers tests from terminal_transcript_test.dart.
void registerDomainModelsTerminalTranscriptTests() {
  group('TerminalTranscript', () {
    test('a spinner reads as its last frame across split escapes', () {
      final transcript = TerminalTranscript()
        ..write('\x1b[999D\x1b[J◐  Upgrading')
        ..write('\x1b[999D\x1b')
        ..write('[J◓  Upgrading.')
        ..write('\x1b[999D\x1b[J\x1b[32m◇\x1b[0m  Upgraded to 1.2.3\n');
      expect(transcript.text, '◇  Upgraded to 1.2.3');
    });

    test('has text once text showed, even after it is cleared', () {
      final transcript = TerminalTranscript();
      expect(transcript.hasText, isFalse);
      transcript
        ..write('\x1b[2J')
        ..write('◐  Upgrading')
        ..write('\x1b[999D\x1b[J');
      expect(transcript.text, isEmpty);
      expect(transcript.hasText, isTrue);
    });

    test('the cursor stays hidden when the output shows it', () {
      final transcript = TerminalTranscript();
      expect(transcript.terminal.cursorVisibleMode, isFalse);
      transcript.write('\x1b[?25l◐  Upgrading\x1b[?25h');
      expect(transcript.terminal.cursorVisibleMode, isFalse);
    });

    test('bare newlines start a line and carriage returns overwrite it', () {
      expect(
        TerminalTranscript.render('\nfetching\nresolving\n 10%\r 55%\r100%\n'),
        'fetching\nresolving\n100%',
      );
    });

    test('joined rows keep the gaps at the end of a wrapped row', () {
      // A tab past the last tab stop moves the field onto the next row.
      expect(
        TerminalTranscript.render('${'a' * 112}\tb'),
        '${'a' * 112}${' ' * 8}b',
      );
      // Erasing the end of a row that continues on the next one.
      expect(
        TerminalTranscript.render('${'a' * 125}\x1b[A\x1b[115G\x1b[K'),
        '${'a' * 114}${' ' * 6}${'a' * 5}',
      );
      // A wide character that does not fit in the last column leaves it
      // blank and moves to the next row; that blank is not text.
      expect(TerminalTranscript.render('${'a' * 119}中x'), '${'a' * 119}中x');
      // After a tab past the last stop a wide character wraps without
      // leaving a blank cell, so the tab keeps all of its gap.
      expect(
        TerminalTranscript.render('${'a' * 112}\t中'),
        '${'a' * 112}${' ' * 8}中',
      );
    });

    test('long lines stay whole and old lines scroll away', () {
      final long = 'a' * (TerminalTranscript.columns + 30);
      expect(TerminalTranscript.render(long), long);

      final transcript = TerminalTranscript(maxLines: 50);
      for (var i = 1; i <= 100; i++) {
        transcript.write('line $i\n');
      }
      final lines = transcript.text.split('\n');
      expect(lines.length, lessThanOrEqualTo(50));
      expect(lines.last, 'line 100');
    });

    test('render keeps the start of a long output', () {
      final output = StringBuffer('root cause\n');
      for (var i = 0; i < 1500; i++) {
        output.write('\x1b[2mcleanup $i\x1b[0m\n');
      }
      final text = TerminalTranscript.render(output.toString());
      expect(text, startsWith('root cause\ncleanup 0\n'));
      expect(text, endsWith('\ncleanup 1499'));
      // A scroll adds up to a screen of rows in one escape.
      for (final scroll in ['\x1b[24S', '\x1b[999S']) {
        final scrolled = TerminalTranscript.render('root cause\n${scroll}done');
        expect(scrolled, startsWith('root cause\n'));
        expect(scrolled, endsWith('done'));
      }
    });

    test('keeps at least a screen of rows', () {
      expect(
        (TerminalTranscript(maxLines: 10)..write('working')).text,
        'working',
      );
    });

    test('the output cannot resize the grid', () {
      final transcript = TerminalTranscript(rows: 6)
        ..write('\x1b[8;5000;5000tdone');
      expect(transcript.terminal.viewWidth, TerminalTranscript.columns);
      expect(transcript.terminal.viewHeight, 6);
      expect(transcript.text, 'done');
    });
  });
}
