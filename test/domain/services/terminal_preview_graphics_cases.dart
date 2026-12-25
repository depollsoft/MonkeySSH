import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:xterm/xterm.dart';

import '../../helpers/terminal_graphics.dart';

/// Registers tests from terminal_preview_graphics_test.dart.
void registerDomainServicesTerminalPreviewGraphicsTests() {
  group('terminal_preview_graphics', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    group('terminal preview image capture', () {
      test('has no images for a plain terminal', () {
        final terminal = Terminal(maxLines: 100)..write('plain output');

        final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;

        expect(snapshot.images, isEmpty);
      });

      test('captures a Unicode-placeholder image as a single merged rect', () {
        final terminal = Terminal(maxLines: 100)..resize(40, 12);
        terminal.graphics.storeImageWithId(
          42,
          solidImage(const ui.Color(0xFFFF0000), 32, 32),
        );
        terminal
          ..write('before\r\n')
          ..write(placeholderGrid(42, cols: 8, rows: 4))
          ..write('\r\nafter');

        final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;

        // A solid 8x4 grid collapses into one rectangle covering all cells.
        expect(snapshot.images, hasLength(1));
        final image = snapshot.images.single;
        expect(image.col, 0);
        expect(image.row, 1, reason: 'image starts on the row after "before"');
        expect(image.colSpan, 8);
        expect(image.rowSpan, 4);
        expect(image.fitToWidth, isFalse);
        expect(image.src, const ui.Rect.fromLTWH(0, 0, 32, 32));
      });

      test('captures a classic placement with an explicit cell span', () {
        final terminal = Terminal(maxLines: 100)
          ..resize(40, 12)
          ..write('row0\r\nrow1\r\nimg:');
        terminal.graphics.storeImageWithId(
          1,
          solidImage(const ui.Color(0xFF0000FF), 24, 24),
        );
        terminal.graphics.placeImage(
          1,
          terminal.buffer.createAnchorFromCursor(),
          cols: 6,
          rows: 2,
        );

        final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;

        final placement = snapshot.images.singleWhere((i) => !i.fitToWidth);
        expect(placement.colSpan, 6);
        expect(placement.rowSpan, 2);
      });

      test('keeps a placement\'s in-cell offset as a fraction of a cell', () {
        final terminal = Terminal(maxLines: 100)
          ..resize(40, 12)
          ..write('img:');
        terminal.graphics
          ..setCellPixelSize(10, 20)
          ..storeImageWithId(1, solidImage(const ui.Color(0xFF00FF00), 8, 8))
          ..placeImage(
            1,
            terminal.buffer.createAnchorFromCursor(),
            cols: 1,
            rows: 1,
            xOffset: 9,
            yOffset: 5,
          );

        final image = SshSession.buildTerminalPreviewSnapshot(terminal)!
            .images
            .single;

        expect(image.xOffset, closeTo(0.9, 1e-9));
        expect(image.yOffset, closeTo(0.25, 1e-9));
      });

      test('maps a source-space crop into a downsampled decoded image', () {
        final terminal = Terminal(maxLines: 100)
          ..resize(40, 12)
          ..write('img:');
        // A 2560px source decoded at half size; Kitty crop coordinates stay in
        // the 2560px source space.
        terminal.graphics.storeDecodedImageWithId(
          2,
          DecodedTerminalImage(
            frames: [
              TerminalImageFrame(
                solidImage(const ui.Color(0xFF0000FF), 1280, 20),
              ),
            ],
            sourceWidth: 2560,
            sourceHeight: 40,
          ),
        );
        terminal.graphics.placeImage(
          2,
          terminal.buffer.createAnchorFromCursor(),
          cols: 6,
          rows: 3,
          srcX: 1280,
          srcWidth: 1280,
        );

        final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;

        expect(
          snapshot.images.single.src,
          const ui.Rect.fromLTWH(640, 0, 640, 20),
        );
      });

      test(
        'drops the previous placeholder ghost, keeping the newest instance',
        () {
          final terminal = Terminal(maxLines: 100)..resize(40, 12);
          terminal.graphics.storeImageWithId(
            7,
            solidImage(const ui.Color(0xFF00FF00), 32, 32),
          );
          // Draw the image, clear the screen, then redraw it lower down.
          terminal
            ..write(placeholderGrid(7, cols: 8, rows: 4))
            ..write('\x1b[H\x1b[2J')
            ..write('\r\n\r\n')
            ..write(placeholderGrid(7, cols: 8, rows: 4));

          final snapshot = SshSession.buildTerminalPreviewSnapshot(terminal)!;

          // Only the most recent placement survives (no lingering ghost copy).
          expect(snapshot.images, hasLength(1));
        },
      );
    });
  });
}
