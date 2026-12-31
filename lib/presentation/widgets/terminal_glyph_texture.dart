// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:xterm/src/core/buffer/cell_flags.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/cell.dart';
import 'package:xterm/src/terminal.dart' show kittyGraphicsPlaceholderCodePoint;

/// What a [TerminalGlyphTexture] needs from the painter it draws for.
abstract interface class TerminalGlyphSource {
  /// The size of a cell in logical pixels.
  Size get cellSize;

  /// The colour that [cellData]'s glyph is drawn in.
  Color resolveMonkeyTerminalCellForegroundColor(CellData cellData);

  /// Whether [charCode] is painted as rectangles instead of a glyph.
  bool isRectPaintedBlockElement(int charCode);

  /// Lays out [charCode] in white the way a row draws it.
  ///
  /// Returns null for a glyph that belongs to a run of text but does not
  /// advance by one cell, so that its neighbours are not in their cells.
  ui.Paragraph? layOutGlyph(
    int charCode, {
    required bool bold,
    required bool italic,
  });
}

/// Draws rows of terminal text as copies out of a texture of glyphs, in one
/// call for the whole screen instead of one for each run of text.
///
/// Only a row whose glyphs are all in the texture is drawn from it. The painter
/// draws every other row as if there were no texture, so a glyph that is not
/// there yet, or never can be, is neither missing nor wrong.
///
/// Glyphs look and stand as in text that Impeller draws: at the nearest quarter
/// of a pixel across, and on whole pixels down. Which whole pixel depends on
/// the glyph and on where between two pixels its row begins, so both come from
/// drawings of the glyph.
///
/// A glyph is drawn into a picture, read back and checked before it goes into
/// the texture, so a drawing that failed never gets there. The texture is
/// dropped whenever the app leaves the screen, where the system may take its
/// graphics memory away. What the last frame drew from it stays until the first
/// frame after that, like everything else in that frame.
class TerminalGlyphTexture with WidgetsBindingObserver {
  /// Creates an empty texture that calls [onChanged] when a repaint can draw
  /// more from it, or has to draw again without it.
  TerminalGlyphTexture(this._source, this.pixelRatio, this.onChanged) {
    WidgetsBinding.instance.addObserver(this);
  }

  /// The side of a page in physical pixels. A full page takes 4 MB.
  static const pageSize = 1024;

  /// The most pages kept, 16 MB in all.
  static const maxPages = 4;

  // The most glyphs in one call.
  static const _maxSpritesPerCall = 4096;

  // The most drawings of glyphs made at once, and the most waiting. Rows ask
  // again for what they still need after each batch.
  static const _maxBatch = 96;
  static const _maxQueue = 4 * _maxBatch;

  // More glyphs than this never fit.
  static const _maxGlyphs = 8192;

  // How long a closed texture stays, so that text with more glyphs than fit does
  // not have them drawn over and over.
  static const _fullFrames = 600;

  // Rows begin at whole logical pixels from the terminal's top. On a screen with
  // any multiple of 10 dots per inch these are multiples of 1/16 physical pixel.
  static const _phases = 16;

  final TerminalGlyphSource _source;

  /// Physical pixels per logical pixel.
  final double pixelRatio;

  // On any other screen the numbers are not exact, and a glyph halfway between
  // two pixels may go either way. There the painter draws every row.
  late final bool _isExact = pixelRatio * _phases % 1 == 0;

  /// Called when a repaint can draw more from the texture, or has to draw
  /// again without it.
  final VoidCallback onChanged;

  final _glyphs = <int, _Glyph>{};
  final _pages = <_Page>[];
  final _queue = <_Request>[];
  // The rows of this frame and of the one before.
  var _rows = <BufferLine, _Row>{};
  var _previousRows = <BufferLine, _Row>{};
  final _cell = CellData.empty();
  final _paint = Paint()..filterQuality = FilterQuality.low;
  // What the row that is laid out needs and the texture does not have.
  final _missing = <(_Glyph, int)>[];
  final _newKeys = <int>[];

  int _generation = 0;
  int _additions = 0;
  int _frame = 0;
  int _closedFrame = 0;
  // No more glyphs until the next reset: the pages are full, drawing glyphs
  // failed, or memory is short.
  bool _closed = false;
  bool _building = false;
  Timer? _timer;

  /// Whether glyphs are waiting to be drawn, or being drawn.
  @visibleForTesting
  bool get isBusy => _building || _timer != null || _queue.isNotEmpty;

  /// Whether glyphs are being drawn.
  @visibleForTesting
  bool get isDrawing => _building;

  late Canvas _canvas;
  Offset _offset = Offset.zero;
  Offset _origin = Offset.zero;
  double _stretch = 1;
  bool _isPlaced = false;
  // The origin's whole pixel down, and how far below that it is.
  int _top = 0;
  double _fraction = 0;
  // Whether a glyph that [flush] has yet to draw leaves its cells.
  bool _hasOverhang = false;

  /// The number of pages.
  int get pages => _pages.length;

  /// The graphics memory that the pages take.
  int get bytes => _pages.fold(0, (sum, page) => sum + page.bytes);

  /// The rows of the last frame that were drawn from the texture. A blank row
  /// needs none.
  int rowsDrawn = 0;

  /// The rows of the last frame that the painter had to draw.
  int rowsLeft = 0;

  /// Forgets every glyph: the font, its size or the colours changed, or the
  /// graphics memory may be gone.
  void reset() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _queue.clear();
    _glyphs.clear();
    _rows.clear();
    _previousRows.clear();
    for (final page in _pages) {
      page.dispose();
    }
    _pages.clear();
    _closed = false;
  }

  /// Releases the texture.
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    _closed = true;
  }

  static bool get _isOffScreen =>
      switch (WidgetsBinding.instance.lifecycleState) {
        null ||
        AppLifecycleState.resumed ||
        AppLifecycleState.inactive => false,
        _ => true,
      };

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isOffScreen) {
      reset();
      onChanged();
    } else {
      _scheduleBuild();
    }
  }

  @override
  void didHaveMemoryPressure() {
    reset();
    // It would take the memory again at once.
    _close();
    onChanged();
  }

  /// Starts a frame of a terminal that is at [offset] on [canvas] and at
  /// [origin] on the screen, in logical pixels, where it is stretched sideways
  /// by [stretch]. Without an [origin], such as while the terminal is zoomed,
  /// the painter draws every row.
  void beginFrame(
    Canvas canvas,
    Offset offset,
    Offset? origin,
    double stretch,
  ) {
    _frame++;
    rowsDrawn = 0;
    rowsLeft = 0;
    _isPlaced = origin != null;
    if (origin == null) return;
    _canvas = canvas;
    _offset = offset;
    _origin = origin;
    final top = origin.dy * pixelRatio;
    _top = top.floor();
    final fraction = top - _top;
    if (stretch != _stretch ||
        (fraction - _fraction).abs() > 0.001 ||
        (_closed && _frame - _closedFrame > _fullFrames)) {
      _stretch = stretch;
      _fraction = fraction;
      reset();
    }
    final rows = _previousRows..clear();
    _previousRows = _rows;
    _rows = rows;
  }

  /// Adds the glyphs of [line] at [offset] to those that [flush] draws.
  ///
  /// Returns false, and adds nothing, when the painter has to draw the row. It
  /// calls [flush] first, to draw the rows above before it.
  bool addLine(BufferLine line, Offset offset) {
    final place = offset - _offset;
    final exactSteps = place.dy * pixelRatio * _phases;
    final steps = exactSteps.round();
    if (!_isPlaced || !_isExact || (exactSteps - steps).abs() > 0.01) {
      if (_hasText(line)) rowsLeft++;
      return false;
    }
    final left = (_origin.dx + place.dx * _stretch) * pixelRatio;
    final phase = steps % _phases;
    final top = _top + (steps - phase) ~/ _phases;
    var row = _previousRows[line];
    if (row == null ||
        row.revision != line.revision ||
        row.left != left ||
        (!row.complete && row.additions != _additions)) {
      row = _layOutRow(line, left, phase);
    }
    _rows[line] = row;
    if (!row.complete || !_hasShifts(row, phase)) {
      rowsLeft++;
      return false;
    }
    if (row.glyphs.isNotEmpty) {
      rowsDrawn++;
    }
    for (var i = 0; i < row.glyphs.length; i++) {
      final glyph = row.glyphs[i];
      final quarters = row.quarters[i];
      final slot = glyph.slots[quarters & 3]!;
      _hasOverhang |= slot.ink.isOverhanging;
      // Pages are drawn one after the other. Where glyphs may overlap, the one
      // further right or down has to be on top.
      if (slot.page.count == _maxSpritesPerCall ||
          (_hasOverhang && _isOtherPagePending(slot.page))) {
        flush();
        _hasOverhang = slot.ink.isOverhanging;
      }
      slot.page.add(
        slot,
        ((quarters >> 2) + slot.ink.dx).toDouble(),
        (top + glyph.shifts[phase] + slot.ink.dy).toDouble(),
        row.colors[i],
      );
    }
    return true;
  }

  static bool _hasText(BufferLine line) {
    for (var i = 0; i < line.length; i++) {
      final charCode = line.getCodePoint(i);
      if (charCode != 0 && charCode != 0x20) return true;
    }
    return false;
  }

  bool _isOtherPagePending(_Page page) {
    for (final other in _pages) {
      if (other != page && other.count > 0) {
        return true;
      }
    }
    return false;
  }

  /// Whether it is known where the glyphs of [row] stand when it begins at
  /// [phase].
  bool _hasShifts(_Row row, int phase) {
    if (row.phase == phase) {
      return true;
    }
    var complete = true;
    for (var i = 0; i < row.glyphs.length; i++) {
      if (row.glyphs[i].shifts[phase] <= _Glyph.askedShift) {
        _request(row.glyphs[i], row.quarters[i] & 3, phase);
        complete = false;
      }
    }
    if (complete) {
      row.phase = phase;
    }
    return complete;
  }

  /// Draws what [addLine] added.
  void flush() {
    if (_pages.every((page) => page.count == 0)) {
      return;
    }
    // In physical pixels of the screen.
    _canvas
      ..save()
      ..translate(_offset.dx, _offset.dy)
      ..scale(1 / _stretch, 1)
      ..translate(-_origin.dx, -_origin.dy)
      ..scale(1 / pixelRatio);
    for (final page in _pages) {
      page.draw(_canvas, _paint);
    }
    _canvas.restore();
    _hasOverhang = false;
  }

  _Row _layOutRow(BufferLine line, double left, int phase) {
    final row = _Row(line.revision, _additions, left);
    _missing.clear();
    _newKeys.clear();
    if (_findGlyphs(row, line)) {
      for (final (glyph, quarter) in _missing) {
        _request(glyph, quarter, phase);
      }
      row.complete = _missing.isEmpty;
    } else {
      _newKeys.forEach(_glyphs.remove);
    }
    return row;
  }

  /// Adds the glyphs of [line] to [row], and those that the texture does not
  /// have to [_missing]. Returns false when the painter has to draw the row
  /// even with all of them.
  bool _findGlyphs(_Row row, BufferLine line) {
    final cell = _cell;
    final cellWidth = _source.cellSize.width * _stretch * pixelRatio;
    for (var i = 0; i < line.length; i++) {
      line.getCellData(i, cell);
      final content = cell.content;
      final charCode = content & CellContent.codepointMask;
      final cells = content >> CellContent.widthShift;
      final flags = cell.flags;
      final column = i;
      if (cells == 2) {
        i++;
      }
      if (charCode == 0 ||
          charCode == kittyGraphicsPlaceholderCodePoint ||
          flags & CellFlags.invisible != 0) {
        continue;
      }
      if (content & CellContent.graphemeFlag != 0 ||
          flags & (CellFlags.overline | CellFlags.strikethrough) != 0 ||
          (cells != 1 && cells != 2) ||
          _source.isRectPaintedBlockElement(charCode)) {
        return false;
      }
      if (charCode == 0x20 || charCode == 0xA0 || charCode == 0x3000) {
        continue;
      }
      final style =
          (flags & CellFlags.bold != 0 ? 2 : 0) |
          (flags & CellFlags.italic != 0 ? 1 : 0);
      final key = charCode << 3 | (cells - 1) << 2 | style;
      if (_glyphs.length == _maxGlyphs && !_closed) {
        _close();
      }
      var glyph = _glyphs[key];
      if (glyph == null && !_closed) {
        glyph = _glyphs[key] = _Glyph(charCode, cells, style);
        _newKeys.add(key);
      }
      if (glyph == null || glyph.rejected) {
        return false;
      }
      // Impeller draws at the nearest quarter of a pixel across.
      final quarters = ((row.left + column * cellWidth) * 4 + 0.5).floor();
      if (glyph.slots[quarters & 3] == null) {
        _missing.add((glyph, quarters & 3));
      } else if (_missing.isEmpty) {
        row.glyphs.add(glyph);
        row.quarters.add(quarters);
        row.colors.add(
          _source.resolveMonkeyTerminalCellForegroundColor(cell).toARGB32(),
        );
      }
    }
    return true;
  }

  void _request(_Glyph glyph, int quarter, int phase) {
    if (_closed || _queue.length >= _maxQueue) {
      return;
    }
    // The images all come from one phase. Text on a grid soon needs a narrow
    // glyph at every quarter. Wide ones are many, and large.
    final imagePhase = glyph.imagePhase ??= phase;
    for (var i = 0; i < 4; i++) {
      if ((i == quarter || glyph.cells == 1) &&
          glyph.requestedQuarters & (1 << i) == 0) {
        glyph.requestedQuarters |= 1 << i;
        _queue.add((glyph: glyph, quarter: i, phase: imagePhase));
      }
    }
    if (phase != imagePhase && glyph.shifts[phase] == _Glyph._unknownShift) {
      glyph.shifts[phase] = _Glyph.askedShift;
      _queue.add((glyph: glyph, quarter: quarter, phase: phase));
    }
    _scheduleBuild();
  }

  void _scheduleBuild() {
    if (_queue.isEmpty || _building || _isOffScreen) {
      return;
    }
    // After this frame, and together with what the next ones ask for.
    _timer ??= Timer(const Duration(milliseconds: 50), () {
      _timer = null;
      unawaited(_build());
    });
  }

  /// Draws the next glyphs asked for, checks them, and puts them on a page.
  Future<void> _build() async {
    final generation = _generation;
    _building = true;
    try {
      final batch = _Batch(_source, pixelRatio, _stretch, _fraction, _queue);
      final pixels = await batch.render();
      if (generation != _generation) {
        return;
      }
      final changed = <_Page>{};
      final results = <VoidCallback>[];
      for (final (request, x, y) in batch.drawings) {
        final (:glyph, :quarter, :phase) = request;
        final ink = batch.findInk(glyph, x, y, pixels);
        if (ink == null) {
          glyph.rejected = true;
        } else if (phase != glyph.imagePhase) {
          results.add(() => glyph.compareWithImage(quarter, phase, ink));
        } else {
          var slot = _pages.lastOrNull?.place(ink, pixels, batch.width);
          if (slot == null) {
            if (_pages.length == maxPages) {
              _close();
              break;
            }
            _pages.add(_Page());
            slot = _pages.last.place(ink, pixels, batch.width)!;
          }
          changed.add(slot.page);
          results.add(() {
            glyph.slots[quarter] = slot;
            glyph.shifts[phase] = 0;
          });
        }
      }
      for (final page in changed) {
        await page.upload();
        if (generation != _generation) {
          return;
        }
      }
      for (final apply in results) {
        apply();
      }
      _additions++;
      onChanged();
    } on Object {
      // The painter goes on to draw every row that lacks a glyph.
      if (generation == _generation) {
        _close();
      }
    } finally {
      _building = false;
      _scheduleBuild();
    }
  }

  void _close() {
    _closed = true;
    _closedFrame = _frame;
    _queue.clear();
  }
}

/// One character in one style, drawn at up to four quarters of a pixel.
class _Glyph {
  _Glyph(this.charCode, this.cells, this.style);

  final int charCode;
  final int cells;
  // Bold as 2, italic as 1.
  final int style;

  /// The images, by the quarter of a pixel that the glyph begins at.
  final slots = List<_Slot?>.filled(4, null);

  static const _unknownShift = -128;

  /// Stands in [shifts] for a drawing that was asked for.
  static const askedShift = -127;

  /// How many pixels lower than in its images the glyph stands, by the part of
  /// a pixel that its row begins at.
  final shifts = Int8List(TerminalGlyphTexture._phases)
    ..fillRange(0, TerminalGlyphTexture._phases, _unknownShift);

  /// The part of a pixel that the images are drawn at.
  int? imagePhase;

  /// The images that are drawn or about to be, as bits.
  int requestedQuarters = 0;

  /// Whether the texture cannot draw this glyph as the painter does.
  bool rejected = false;

  /// Finds out how much lower the glyph stands at [phase], where its ink is
  /// [ink], than in its image.
  void compareWithImage(int quarter, int phase, _Ink ink) {
    final image = slots[quarter]?.ink;
    if (image != null &&
        image.width == ink.width &&
        image.height == ink.height) {
      shifts[phase] = ink.dy - image.dy;
    } else {
      rejected = true;
    }
  }
}

typedef _Request = ({_Glyph glyph, int quarter, int phase});

/// The part of a drawing that has ink.
typedef _Ink = ({
  int left,
  int top,
  int width,
  int height,
  // From the whole pixel that the cell begins in.
  int dx,
  int dy,
  bool isOverhanging,
});

/// Where a glyph is on a page.
typedef _Slot = ({_Page page, double left, double top, _Ink ink});

/// The glyphs of a line of the terminal and the quarters of a physical pixel
/// that they begin at.
class _Row {
  _Row(this.revision, this.additions, this.left);

  final int revision;
  final int additions;
  final double left;
  final glyphs = <_Glyph>[];
  final quarters = <int>[];
  final colors = <int>[];
  bool complete = false;

  /// Where the row last began with every glyph's shift known.
  int? phase;
}

/// One image of glyphs, and the copies out of it that the frame needs.
class _Page {
  static const _size = TerminalGlyphTexture.pageSize;
  static const _capacity = TerminalGlyphTexture._maxSpritesPerCall;

  final _pixels = Uint32List(_size * _size);
  // Glyphs stand on shelves from the top down, with a free pixel around each.
  int _x = 1;
  int _y = 1;
  int _shelfHeight = 0;

  ui.Image? _image;
  bool _isDisposed = false;

  int count = 0;
  final _transforms = Float32List(_capacity * 4);
  final _rects = Float32List(_capacity * 4);
  final _colors = Int32List(_capacity);

  /// The graphics memory of the image.
  int get bytes => (_image?.width ?? 0) * (_image?.height ?? 0) * 4;

  /// Copies [ink] out of [pixels], which are [stride] wide. Returns null when
  /// there is no room.
  _Slot? place(_Ink ink, Uint32List pixels, int stride) {
    if (_x + ink.width >= _size) {
      _x = 1;
      _y += _shelfHeight + 1;
      _shelfHeight = 0;
    }
    if (_y + ink.height >= _size) {
      return null;
    }
    for (var row = 0; row < ink.height; row++) {
      final to = (_y + row) * _size + _x;
      final from = (ink.top + row) * stride + ink.left;
      _pixels.setRange(to, to + ink.width, pixels, from);
    }
    final slot = (
      page: this,
      left: _x.toDouble(),
      top: _y.toDouble(),
      ink: ink,
    );
    _x += ink.width + 1;
    _shelfHeight = math.max(_shelfHeight, ink.height);
    return slot;
  }

  /// Makes an image of the pixels, as tall as the shelves need it, and draws
  /// from it from now on.
  Future<void> upload() async {
    final height = math.min(_size, (_y + _shelfHeight + 128) & ~127);
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      _pixels.buffer.asUint8List(0, _size * height * 4),
    );
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: _size,
        height: height,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      codec = await descriptor.instantiateCodec();
      final frame = await codec.getNextFrame();
      _image?.dispose();
      _image = frame.image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
    if (_isDisposed) {
      dispose();
    }
  }

  void add(_Slot slot, double x, double y, int color) {
    final i = count * 4;
    // Not rotated and not scaled: a pixel of the page is one of the screen.
    _transforms[i] = 1;
    _transforms[i + 1] = 0;
    _transforms[i + 2] = x;
    _transforms[i + 3] = y;
    _rects[i] = slot.left;
    _rects[i + 1] = slot.top;
    _rects[i + 2] = slot.left + slot.ink.width;
    _rects[i + 3] = slot.top + slot.ink.height;
    _colors[count++] = color;
  }

  void draw(Canvas canvas, Paint paint) {
    if (count == 0) {
      return;
    }
    canvas.drawRawAtlas(
      _image!,
      Float32List.sublistView(_transforms, 0, count * 4),
      Float32List.sublistView(_rects, 0, count * 4),
      Int32List.sublistView(_colors, 0, count),
      BlendMode.modulate,
      null,
      paint,
    );
    count = 0;
  }

  void dispose() {
    _isDisposed = true;
    _image?.dispose();
    _image = null;
  }
}

/// Draws glyphs in white, each in a box of its own with room around it.
class _Batch {
  /// Takes as many requests off [queue] as fit.
  _Batch(
    TerminalGlyphSource source,
    double pixelRatio,
    double stretch,
    double fraction,
    List<_Request> queue,
  ) : _cellWidth = source.cellSize.width * stretch * pixelRatio {
    final cell = Size(_cellWidth, source.cellSize.height * pixelRatio);
    _overhang = (cell.width / 8).ceil() + 1;
    _marginX = _overhang + 2;
    _marginY = (cell.height / 3).ceil();
    _boxWidth = (cell.width * 2).ceil() + _marginX * 2 + 1;
    _boxHeight = cell.height.ceil() + _marginY * 2;
    final perRow = _maxWidth ~/ _boxWidth;
    final requests = queue
        .take(
          math.min(
            TerminalGlyphTexture._maxBatch,
            perRow * (_maxHeight ~/ _boxHeight),
          ),
        )
        .toList();
    if (requests.isEmpty) {
      throw StateError('The cells are too large.');
    }
    queue.removeRange(0, requests.length);
    width = perRow * _boxWidth;
    _height = (requests.length / perRow).ceil() * _boxHeight;
    final canvas = Canvas(_recorder)..scale(pixelRatio * stretch, pixelRatio);
    for (final request in requests) {
      final glyph = request.glyph;
      final paragraph = source.layOutGlyph(
        glyph.charCode,
        bold: glyph.style & 2 != 0,
        italic: glyph.style & 1 != 0,
      );
      if (paragraph == null) {
        glyph.rejected = true;
        continue;
      }
      final x = drawings.length % perRow * _boxWidth;
      final y = drawings.length ~/ perRow * _boxHeight;
      canvas.drawParagraph(
        paragraph,
        Offset(
          (x + _marginX + request.quarter / 4) / (pixelRatio * stretch),
          (y +
                  _marginY +
                  fraction +
                  request.phase / TerminalGlyphTexture._phases +
                  _bias) /
              pixelRatio,
        ),
      );
      paragraph.dispose();
      drawings.add((request, x, y));
    }
  }

  // The largest drawing in physical pixels, which takes 8 MB.
  static const _maxWidth = 1024;
  static const _maxHeight = 2048;

  final double _cellWidth;
  final _recorder = ui.PictureRecorder();

  /// What was drawn, and where its box is.
  final drawings = <(_Request, int, int)>[];
  late final int width;
  late final int _height;
  late final int _boxWidth;
  late final int _boxHeight;
  late final int _marginX;
  late final int _marginY;
  late final int _overhang;

  // A glyph may stand just halfway between two pixels down. This makes the
  // rounding here go the way it goes on the screen, where the numbers are exact.
  static const _bias = 1 / 2048;

  /// The pixels drawn. Unlike `Picture.toImageSync` this throws when drawing
  /// failed, and does not hold up the UI thread.
  Future<Uint32List> render() async {
    final picture = _recorder.endRecording();
    try {
      final image = await picture.toImage(width, _height);
      try {
        final data = await image.toByteData();
        return data!.buffer.asUint32List(data.offsetInBytes, width * _height);
      } finally {
        image.dispose();
      }
    } finally {
      picture.dispose();
    }
  }

  /// Whether [glyph] may have colours of its own although it is white.
  static bool _mayBeEmoji(_Glyph glyph) => switch (glyph.charCode) {
    0x25AB || 0x25FB => true,
    >= 0x2300 && < 0x2C00 || >= 0x1F000 && < 0x1FB00 => glyph.cells == 2,
    _ => false,
  };

  /// The ink of [glyph] in the box at [boxX] and [boxY].
  ///
  /// Null if there is none, if it is not white, if it leaves its cells by more
  /// than the lines of a frame need to meet, or if some may be missing at the
  /// top or bottom.
  _Ink? findInk(_Glyph glyph, int boxX, int boxY, Uint32List pixels) {
    var left = _boxWidth;
    var top = _boxHeight;
    var right = -1;
    var bottom = -1;
    for (var y = 0; y < _boxHeight; y++) {
      final start = (boxY + y) * width + boxX;
      for (var x = 0; x < _boxWidth; x++) {
        final pixel = pixels[start + x];
        if (pixel != 0) {
          left = math.min(left, x);
          right = math.max(right, x);
          top = math.min(top, y);
          bottom = y;
          // White ink has the same value in all four bytes.
          if (pixel != (pixel & 0xFF) * 0x01010101) {
            return null;
          }
        }
      }
    }
    final cells = glyph.cells * _cellWidth;
    final cellBottom = _boxHeight - _marginY;
    if (right < 0 ||
        _mayBeEmoji(glyph) ||
        left < _marginX - _overhang ||
        right > _marginX + cells.ceil() + _overhang ||
        top == 0 ||
        bottom == _boxHeight - 1) {
      return null;
    }
    return (
      left: boxX + left,
      top: boxY + top,
      width: right - left + 1,
      height: bottom - top + 1,
      dx: left - _marginX,
      dy: top - _marginY,
      // Cells may meet within a pixel, and the glyph may stand a pixel higher
      // or lower elsewhere.
      isOverhanging:
          left < _marginX ||
          right >= _marginX + cells.floor() ||
          top <= _marginY + 1 ||
          bottom >= cellBottom - 2,
    );
  }
}
