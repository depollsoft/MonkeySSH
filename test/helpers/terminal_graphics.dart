import 'dart:ui' as ui;

import 'package:xterm/xterm.dart';

/// Kitty row/column placeholder diacritics (row/column order), enough to drive
/// small placeholder grids in tests.
const _kittyDiacritics = <int>[
  0x0305,
  0x030D,
  0x030E,
  0x0310,
  0x0312,
  0x033D,
  0x033E,
  0x033F,
  0x0346,
  0x034A,
  0x034B,
  0x034C,
  0x0350,
  0x0351,
  0x0352,
  0x0357,
  0x035B,
  0x0363,
  0x0364,
  0x0365,
  0x0366,
  0x0367,
  0x0368,
  0x0369,
];

/// An image of [width] by [height] pixels filled with [color].
ui.Image solidImage(ui.Color color, int width, int height) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = color,
  );
  return recorder.endRecording().toImageSync(width, height);
}

/// Emits the Kitty Unicode-placeholder cells for [imageId] across [cols]x[rows]
/// cells, exactly as a kitty-aware client does.
String placeholderGrid(int imageId, {required int cols, required int rows}) {
  final placeholder = String.fromCharCode(kittyGraphicsPlaceholderCodePoint);
  final r = (imageId >> 16) & 0xFF;
  final g = (imageId >> 8) & 0xFF;
  final b = imageId & 0xFF;
  final buffer = StringBuffer();
  for (var row = 0; row < rows; row++) {
    buffer.write('\x1b[38;2;$r;$g;${b}m');
    for (var col = 0; col < cols; col++) {
      buffer
        ..write(placeholder)
        ..writeCharCode(_kittyDiacritics[row])
        ..writeCharCode(_kittyDiacritics[col]);
    }
    buffer.write('\x1b[39m');
    if (row < rows - 1) buffer.write('\r\n');
  }
  return buffer.toString();
}

/// Waits until [terminal] has decoded and placed an image.
Future<void> waitForPlacement(Terminal terminal) async {
  for (
    var attempt = 0;
    attempt < 20 && !terminal.graphics.hasPlacements;
    attempt += 1
  ) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
