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
  });
}
