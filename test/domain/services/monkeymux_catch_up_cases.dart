import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/terminal_hyperlink_tracker.dart';
import 'package:xterm/xterm.dart';

/// Registers tests for the output MonkeyMux sends an app in the background.
///
/// Instead of every redraw it sends a catch-up
/// (remote/monkeymux/vtscreen_catchup.go), which has to leave the app's
/// terminal as the redraws would have. `vtscreen_catchup_test.go` checks that
/// the catch-ups in the file are the ones the server makes.
void registerDomainServicesMonkeyMuxCatchUpTests() {
  group('MonkeyMux catch-up', () {
    final cases = jsonDecode(
      File('remote/monkeymux/testdata/catch_up_parity.json').readAsStringSync(),
    ) as List<dynamic>;
    for (final entry in cases.cast<Map<String, dynamic>>()) {
      test('ends as the output does: ${entry['name']}', () {
        final size = (entry['size'] as List<dynamic>).cast<int>();
        final before = entry['before'] as String;
        // Prints the program's last glyph again, wherever that was.
        const repeat = '\x1b[2b';
        final want = _App(size)
          ..terminal.write(before)
          ..terminal.write(entry['after'] as String)
          ..terminal.write(repeat);
        final got = _App(size)
          ..terminal.write(before)
          ..terminal.write(entry['catchUp'] as String)
          ..terminal.write(repeat);
        expect(got.describe(), want.describe());
        final top = got.terminal.buffer.scrollBack;
        for (final link
            in (entry['links'] as List<dynamic>).cast<List<dynamic>>()) {
          final offset = CellOffset(link[0] as int, top + (link[1] as int));
          expect(got.links.resolveLinkAt(offset), link[2], reason: '$offset');
        }
      });
    }

    test('goes on after what does not change the screen', () {
      final harmless = jsonDecode(
        File('remote/monkeymux/testdata/catch_up_harmless.json')
            .readAsStringSync(),
      ) as List<dynamic>;
      const before = 'notes\r\n\x1b[31mred';
      for (final sequence in harmless.cast<String>()) {
        final want = _App([20, 5])..terminal.write('$before\x1b[2b');
        final got = _App([20, 5])..terminal.write('$before$sequence\x1b[2b');
        expect(got.describe(), want.describe(), reason: jsonEncode(sequence));
      }
    });
  });
}

class _App {
  _App(List<int> size) {
    links.attach(terminal);
    terminal
      ..resize(size[0], size[1])
      ..onPrivateOSC = links.handlePrivateOsc
      ..onTitleChange = ((value) => title = value)
      ..onIconChange = ((value) => icon = value);
  }

  final terminal = Terminal(maxLines: 200);
  final links = TerminalHyperlinkTracker();
  String? title;
  String? icon;

  /// Every line with its colours and wraps, and what the next output starts
  /// from.
  List<String> describe() {
    final buffer = terminal.buffer;
    final cell = CellData.empty();
    final lines = <String>[];
    for (var y = 0; y < buffer.lines.length; y++) {
      final line = buffer.lines[y];
      final text = StringBuffer(line.isWrapped ? '+' : ' ');
      for (var x = 0; x < terminal.viewWidth; x++) {
        line.getCellData(x, cell);
        text.write(
          '${cell.content}/${line.getGrapheme(x)}/${cell.foreground}/'
          '${cell.background}/${cell.flags} ',
        );
      }
      lines.add('$text');
    }
    return [
      ...lines,
      'cursor ${buffer.cursorX},${buffer.cursorY} ${terminal.cursorVisibleMode}',
      'pen ${terminal.cursor.foreground}/${terminal.cursor.background}/${terminal.cursor.attrs}',
      'alternate screen ${terminal.isUsingAltBuffer}',
      'synchronized ${terminal.isMonkeyMuxSynchronizedOutputOpen}',
      'title $title, icon $icon',
    ];
  }
}
