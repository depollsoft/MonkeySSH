import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:test/test.dart';
import 'package:xterm/xterm.dart';

@GenerateNiceMocks([MockSpec<EscapeHandler>()])
import 'parser_cases.mocks.dart';

void registerEscapeParserTests() {
  group('EscapeParser', () {
    test('can parse window manipulation', () {
      final parser = EscapeParser(MockEscapeHandler());
      parser.write('\x1b[8;24;80t');
      verify(parser.handler.resize(80, 24));
    });

    test('can parse private host window manipulation', () {
      final parser = EscapeParser(MockEscapeHandler());
      parser.write('\x1b[?8;24;80t');
      verify(parser.handler.resizeFromHost(80, 24));
    });

    group('private-marker CSI sequences', () {
      test('a prefixed sequence ending in m is not SGR', () {
        // XTMODKEYS `CSI > 4 ; 2 m` (modifyOtherKeys) is emitted by xterm and
        // by TUIs such as OpenCode on attach. Dispatching on the final byte
        // alone read it as SGR 4 + 2 and underlined every cell drawn after.
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[>4;2m');
        verifyNever(parser.handler.setCursorUnderline());
        verifyNever(parser.handler.setCursorFaint());
        verify(parser.handler.unknownCSI('m'.codeUnitAt(0)));
      });

      test('every private marker is excluded from SGR', () {
        for (final prefix in ['<', '=', '>', '?']) {
          final parser = EscapeParser(MockEscapeHandler());
          parser.write('\x1b[${prefix}1m');
          verifyNever(parser.handler.setCursorBold());
        }
      });

      test('an unprefixed SGR still applies', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4m');
        verify(parser.handler.setCursorUnderline());
      });

      test('a leading empty parameter is not a private marker', () {
        // `;` is not in the private-marker range, so `CSI ; 1 m` -- legal SGR
        // with an omitted first parameter -- must still be handled.
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[;1m');
        verify(parser.handler.setCursorBold());
      });

      test('only the unprefixed, > and = forms are device attribute requests',
          () {
        final primary = EscapeParser(MockEscapeHandler())..write('\x1b[c');
        verify(primary.handler.sendPrimaryDeviceAttributes());

        final zero = EscapeParser(MockEscapeHandler())..write('\x1b[0c');
        verify(zero.handler.sendPrimaryDeviceAttributes());

        final secondary = EscapeParser(MockEscapeHandler())..write('\x1b[>c');
        verify(secondary.handler.sendSecondaryDeviceAttributes());

        final tertiary = EscapeParser(MockEscapeHandler())..write('\x1b[=c');
        verify(tertiary.handler.sendTertiaryDeviceAttributes());
      });

      test('a DEC-private c sequence is ignored, not answered as DA1', () {
        // `TERM=linux` appends the console cursor-size sequences `CSI ? 1 c` /
        // `CSI ? 0 c` to civis/cnorm, so answering them turned every
        // hide/show-cursor in vim or tmux into an echoed DA1 reply.
        for (final request in ['\x1b[?1c', '\x1b[?0c']) {
          final parser = EscapeParser(MockEscapeHandler());
          parser.write(request);
          verifyNever(parser.handler.sendPrimaryDeviceAttributes());
          verify(parser.handler.unknownCSI('c'.codeUnitAt(0)));
        }
      });

      test('a private or intermediate form does not run the plain sequence',
          () {
        for (final sequence in [
          '\x1b[?2;1;0S', // XTSMGRAPHICS, not SU
          '\x1b[>1T', // XTRMTITLE, not SD
          '\x1b[?7r', // XTRESTORE, not DECSTBM
          '\x1b[>4;1f', // XTFMTKEYS, not HVP
          '\x1b[>4g', // XTQFMTKEYS, not TBC
          '\x1b[2 @', // SL, not ICH
          '\x1b[2 A', // SR, not CUU
          '\x1b[1#P', // XTPUSHCOLORS, not DCH
          '\x1b[18;1;20;9;7\$t', // DECRARA, not a window operation
          '\x1b[?18t', // not a request for the terminal size
          '\x1b[>4h',
          '\x1b[1 c',
        ]) {
          final handler = MockEscapeHandler();
          EscapeParser(handler).write(sequence);
          verify(
            handler.unknownCSI(sequence.codeUnitAt(sequence.length - 1)),
          ).called(1);
          verifyNoMoreInteractions(handler);
        }
      });

      test('DECSED and DECSEL erase like ED and EL', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[?2J\x1b[?1K');
        verify(parser.handler.eraseDisplay());
        verify(parser.handler.eraseLineLeft());
      });
    });

    group('CBT and CHT', () {
      test('CSI Z dispatches a backward tab, defaulting to one stop', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[Z');
        verify(parser.handler.cursorBackwardTab(1));
        parser.write('\x1b[3Z');
        verify(parser.handler.cursorBackwardTab(3));
      });

      test('CSI I dispatches a forward tab, defaulting to one stop', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[I');
        verify(parser.handler.cursorForwardTab(1));
        parser.write('\x1b[2I');
        verify(parser.handler.cursorForwardTab(2));
      });

      test('a zero parameter still means one stop', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[0Z\x1b[0I');
        verify(parser.handler.cursorBackwardTab(1));
        verify(parser.handler.cursorForwardTab(1));
      });
    });

    group('SGR extended color', () {
      test('legacy semicolon truecolor foreground', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[38;2;255;128;0m');
        verify(parser.handler.setForegroundColorRgb(255, 128, 0));
      });

      test('legacy semicolon indexed background', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[48;5;160m');
        verify(parser.handler.setBackgroundColor256(160));
      });

      test('colon truecolor foreground with empty color space', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[38:2::255:128:0m');
        verify(parser.handler.setForegroundColorRgb(255, 128, 0));
      });

      test('colon truecolor foreground without color space', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[38:2:255:128:0m');
        verify(parser.handler.setForegroundColorRgb(255, 128, 0));
      });

      test('colon indexed foreground', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[38:5:160m');
        verify(parser.handler.setForegroundColor256(160));
      });

      test('colon truecolor background with explicit color space id', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[48:2:1:10:20:30m');
        verify(parser.handler.setBackgroundColorRgb(10, 20, 30));
      });

      test('colon SGR does not bleed into following attributes', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[1;38:5:208;4m');
        verify(parser.handler.setCursorBold());
        verify(parser.handler.setForegroundColor256(208));
        verify(parser.handler.setCursorUnderline());
      });

      test(
        'missing extended color arguments do not leak into later params',
        () {
          final parser = EscapeParser(MockEscapeHandler());
          expect(() => parser.write('\x1b[38m'), returnsNormally);
          expect(() => parser.write('\x1b[38;5m'), returnsNormally);
          parser.write('\x1b[48;2;255;31m');
          verifyNever(parser.handler.setCursorBlink());
          verifyNever(parser.handler.setBackgroundColorRgb(255, 31, 0));
          verify(parser.handler.setForegroundColor16(NamedColor.red));
        },
      );

      test('unknown extended color mode does not skip following attributes',
          () {
        final parser = EscapeParser(MockEscapeHandler());

        parser.write('\x1b[38;7;3m');

        verifyNever(parser.handler.setCursorInverse());
        verify(parser.handler.setCursorItalic());
      });
    });

    group('SGR underline and overline', () {
      test('empty SGR parameter resets style', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[31;m');
        verify(parser.handler.setForegroundColor16(NamedColor.red));
        verify(parser.handler.resetCursorStyle());
      });

      test('legacy single underline (4)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4m');
        verify(parser.handler.setCursorUnderline());
      });

      test('curly underline (4:3)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4:3m');
        verify(parser.handler.setCursorUnderlineStyle(UnderlineStyle.curly));
      });

      test('dotted underline (4:4)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4:4m');
        verify(parser.handler.setCursorUnderlineStyle(UnderlineStyle.dotted));
      });

      test('underline off via sub-parameter (4:0)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4:0m');
        verify(parser.handler.setCursorUnderlineStyle(UnderlineStyle.none));
      });

      test('double underline (21)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[21m');
        verify(parser.handler.setCursorUnderlineStyle(UnderlineStyle.double));
      });

      test('22 clears both bold and faint', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[22m');
        verify(parser.handler.unsetCursorBold());
        verify(parser.handler.unsetCursorFaint());
      });

      test('overline on and off (53 / 55)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[53m');
        verify(parser.handler.setCursorOverline());
        parser.write('\x1b[55m');
        verify(parser.handler.unsetCursorOverline());
      });
    });

    group('SGR underline color', () {
      test('indexed underline color (58:5:n)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[58:5:160m');
        verify(parser.handler.setUnderlineColor256(160));
      });

      test('legacy indexed underline color (58;5;n)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[58;5;160m');
        verify(parser.handler.setUnderlineColor256(160));
      });

      test('truecolor underline color (58:2::r:g:b)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[58:2::10:20:30m');
        verify(parser.handler.setUnderlineColorRgb(10, 20, 30));
      });

      test('reset underline color (59)', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[59m');
        verify(parser.handler.resetUnderlineColor());
      });

      test('combined curly underline with color does not bleed', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b[4:3;58:2::255:0:0mX');
        verify(parser.handler.setCursorUnderlineStyle(UnderlineStyle.curly));
        verify(parser.handler.setUnderlineColorRgb(255, 0, 0));
        verify(parser.handler.writeChar(0x58));
      });
    });

    group('robustness', () {
      test('numeric saturation survives chunking and resets per parameter', () {
        for (final digits in ['2147483647', '2147483648', '9' * 300]) {
          final handler = MockEscapeHandler();
          final parser = EscapeParser(handler)..write('\x1b[');
          for (final digit in digits.split('')) {
            parser.write(digit);
          }
          parser.write(';5H\x1b[3C');
          verify(handler.setCursor(4, 0x7ffffffe)).called(1);
          verify(handler.moveCursorX(3)).called(1);
        }
      });

      test('designates G2 and G3 charsets', () {
        final parser = EscapeParser(MockEscapeHandler());
        parser.write('\x1b*0\x1b+B');
        verify(parser.handler.designateCharset(2, '0'.codeUnitAt(0)));
        verify(parser.handler.designateCharset(3, 'B'.codeUnitAt(0)));
      });

      test('caps the number of CSI parameters without hanging', () {
        final parser = EscapeParser(MockEscapeHandler());
        final huge = '\x1b[${List.filled(5000, '1').join(';')}m';
        expect(() => parser.write(huge), returnsNormally);
      });

      test('caps the number of colon sub-parameters', () {
        final parser = EscapeParser(MockEscapeHandler());
        final huge = '\x1b[38:${List.filled(5000, '1').join(':')}m';
        expect(() => parser.write(huge), returnsNormally);
      });
    });

    group('Kitty graphics (APC)', () {
      test('parses args and decodes the base64 payload', () {
        final handler = MockEscapeHandler();
        // 'hi' -> base64 'aGk='
        EscapeParser(handler).write('\x1b_Ga=T,f=100;aGk=\x1b\\');
        final args = verify(
          handler.graphicsCommandStart(captureAny),
        ).captured.single;
        expect(args, {'a': 'T', 'f': '100'});
        final chunk = verify(
          handler.graphicsDataChunk(captureAny),
        ).captured.single;
        expect(chunk, [0x68, 0x69]);
        verify(handler.graphicsCommandEnd());
      });

      test('m=1 marks a non-final chunk (no end yet)', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b_Ga=t,m=1;aGk=\x1b\\');
        verify(handler.graphicsCommandStart(captureAny));
        verifyNever(handler.graphicsCommandEnd());
      });

      test('command without payload still starts and ends', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b_Ga=d\x1b\\');
        final args = verify(
          handler.graphicsCommandStart(captureAny),
        ).captured.single;
        expect(args, {'a': 'd'});
        verifyNever(handler.graphicsDataChunk(captureAny));
        verify(handler.graphicsCommandEnd());
      });

      test('unknown APC is consumed without leaking payload as text', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b_Xsome data\x1b\\hi');
        verifyNever(handler.graphicsCommandStart(captureAny));
        // The trailing "hi" is still written normally.
        verify(handler.writeChar(0x68));
        verify(handler.writeChar(0x69));
      });

      test('a command split across writes is dispatched once', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler)
          ..write('\x1b_Ga=T;aG')
          ..write('k=\x1b\\');
        verify(handler.graphicsCommandStart(captureAny)).called(1);
        verify(handler.graphicsCommandEnd()).called(1);
      });
    });

    group('ESC re-enters the escape state', () {
      // ECMA-48/VT500: an ESC aborts whatever sequence is being collected and
      // starts a new one. Swallowing it instead lets a duplicated or stray ESC
      // turn the sequence that follows into visible garbage, e.g. `ESC ESC ] 8
      // ; id=...` printing the hyperlink introducer as literal text.
      test('duplicated ESC still dispatches the OSC that follows', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write(
          '\x1b\x1b]8;id=md-7nao1v;https://example.com/x\x1b\\',
        );
        verify(
          handler.unknownOSC('8', ['id=md-7nao1v', 'https://example.com/x']),
        ).called(1);
        verifyNever(handler.writeChar(0x5d)); // ']'
      });

      test('duplicated ESC still dispatches the CSI that follows', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b\x1b[38;5;214m');
        verify(handler.setForegroundColor256(214)).called(1);
        verifyNever(handler.writeChar(0x5b)); // '['
      });

      test('ESC ends a truncated CSI instead of being absorbed by it', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b[38;5\x1b]0;title\x07');
        verify(handler.setTitle('title')).called(1);
      });

      test('ESC ends a truncated OSC instead of swallowing the next escape',
          () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b]0;trunc\x1b]2;title\x07');
        verify(handler.setTitle('title')).called(1);
        verifyNever(handler.setTitle('trunc'));
      });

      test('a truncated OSC does not dispatch its partial parameters', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b]8;id=x;https://cut\x1b[38;5;214m');
        verifyNever(handler.unknownOSC(any, any));
        verify(handler.setForegroundColor256(214)).called(1);
      });

      test('ESC ends a truncated APC instead of swallowing the next escape',
          () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b_Ga=T;aGk\x1b]2;title\x07');
        verify(handler.setTitle('title')).called(1);
        verifyNever(handler.graphicsCommandStart(captureAny));
      });

      test('ESC ends a truncated DCS instead of swallowing the next escape',
          () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1bP+q544\x1b]2;title\x07');
        verify(handler.setTitle('title')).called(1);
        verifyNever(handler.sendTermcapReport(any));
      });

      test('ESC is not taken as a charset designation name', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler).write('\x1b(\x1b]2;title\x07');
        verify(handler.setTitle('title')).called(1);
        verifyNever(handler.designateCharset(any, any));
      });

      test('an aborted APC cancels an open m=1 graphics transmission', () {
        // Without the cancel, `_graphicsActive` stays set and Terminal swallows
        // the next image's args as a continuation of the broken transmission.
        final handler = MockEscapeHandler();
        final parser = EscapeParser(handler)
          ..write('\x1b_Ga=T,f=100,m=1;AAAA\x1b\\')
          ..write('\x1b_Gm=0;BBBB\x1b[0m');
        verify(handler.graphicsCommandAbort()).called(1);
        verifyNever(handler.graphicsCommandEnd());

        parser.write('\x1b_Ga=T,f=100;CCCC\x1b\\');
        verify(handler.graphicsCommandEnd()).called(1);
      });

      test('CAN and SUB cancel an OSC without running it', () {
        for (final cancel in ['\x18', '\x1a']) {
          final handler = MockEscapeHandler();
          EscapeParser(handler)
              .write('\x1b]2;cancelled${cancel}x\x1b]8;;https://e.x\x07');
          verifyNever(handler.setTitle(any));
          // The cancelling byte is consumed and parsing resumes in ground.
          verify(handler.writeChar(0x78)).called(1);
          verify(handler.unknownOSC('8', ['', 'https://e.x'])).called(1);
        }
      });

      test('CAN, SUB and C1 controls discard a Kitty graphics APC', () {
        for (final cancel in ['\x18', '\x1a', '\x9b']) {
          // Cut short in the payload, then in the control keys.
          for (final input in [
            '\x1b_Ga=t,f=24,s=1,v=1,i=7;AAAA$cancel',
            '\x1b_Ga=t,f=2$cancel',
          ]) {
            final handler = MockEscapeHandler();
            EscapeParser(handler).write(input);
            verifyNever(handler.graphicsCommandStart(captureAny));
            verifyNever(handler.graphicsCommandEnd());
            verify(handler.graphicsCommandAbort()).called(1);
          }
          final handler = MockEscapeHandler();
          EscapeParser(handler).write('\x1b_Ga=t,f=2$cancel\x1b_Ga=d\x1b\\');
          verify(handler.graphicsCommandAbort()).called(1);
          final args = verify(
            handler.graphicsCommandStart(captureAny),
          ).captured.single;
          expect(args, {'a': 'd'});
        }
      });

      test('CAN and SUB end a skipped string', () {
        for (final cancel in ['\x18', '\x1a']) {
          final handler = MockEscapeHandler();
          EscapeParser(handler).write('\x1b_Xskipped${cancel}hi');
          verify(handler.writeChar(0x68)).called(1);
          verify(handler.writeChar(0x69)).called(1);
        }
      });

      test('a trailing lone ESC is still buffered across writes', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler)
          ..write('\x1b\x1b')
          ..write(']2;title\x07');
        verify(handler.setTitle('title')).called(1);
      });

      test('incremental string sequences survive 1-byte chunking', () {
        final handler = MockEscapeHandler();
        final parser = EscapeParser(handler);
        const sequences = '\x1b]2;chunked-title\x1b\\'
            '\x1bP+q544e\x1b\\'
            '\x1b_Ga=T,f=100;aGk=\x1b\\'
            '\x1bXignored\x1b\\ok';
        for (var i = 0; i < sequences.length; i++) {
          parser.write(sequences[i]);
        }
        verify(handler.setTitle('chunked-title')).called(1);
        verify(handler.sendTermcapReport(['544e'])).called(1);
        final args = verify(
          handler.graphicsCommandStart(captureAny),
        ).captured.single;
        expect(args, {'a': 'T', 'f': '100'});
        final chunk = verify(
          handler.graphicsDataChunk(captureAny),
        ).captured.single;
        expect(chunk, [0x68, 0x69]);
        verify(handler.graphicsCommandEnd()).called(1);
        verify(handler.writeChar(0x6f)).called(1); // 'o'
        verify(handler.writeChar(0x6b)).called(1); // 'k'
      });

      test('ESC split across writes aborts an in-flight OSC and runs CSI', () {
        final handler = MockEscapeHandler();
        EscapeParser(handler)
          ..write('\x1b]2;aborted\x1b')
          ..write('[38;5;214m');
        verifyNever(handler.setTitle(any));
        verify(handler.setForegroundColor256(214)).called(1);
      });

      test('oversized OSC and DCS are capped and resume cleanly', () {
        final handler = MockEscapeHandler();
        final parser = EscapeParser(handler);
        parser.write('\x1b]2;');
        final chunk = 'a' * 65536;
        for (var i = 0; i < 80; i++) {
          parser.write(chunk);
        }
        parser.write('\x07');
        verifyNever(handler.setTitle(any));

        parser.write('\x1bP+q');
        for (var i = 0; i < 4; i++) {
          parser.write(chunk);
        }
        parser.write('\x1b\\');
        verifyNever(handler.sendTermcapReport(any));

        parser.write('\x1b]2;after-cap\x07');
        verify(handler.setTitle('after-cap')).called(1);
      });
    });
  });
}
