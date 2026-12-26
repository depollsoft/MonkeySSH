import 'dart:collection';
import 'dart:math' show max, min;

import 'package:xterm/src/core/buffer/cell_offset.dart';
import 'package:xterm/src/core/buffer/line.dart';
import 'package:xterm/src/core/buffer/range.dart';
import 'package:xterm/src/core/buffer/range_line.dart';
import 'package:xterm/src/core/charset.dart';
import 'package:xterm/src/core/cursor.dart';
import 'package:xterm/src/core/graphics_manager.dart';
import 'package:xterm/src/core/reflow.dart';
import 'package:xterm/src/core/semantic_prompt.dart';
import 'package:xterm/src/core/state.dart';
import 'package:xterm/src/utils/circular_buffer.dart';
import 'package:xterm/src/utils/grapheme.dart';
import 'package:xterm/src/utils/unicode_grapheme.dart';
import 'package:xterm/src/utils/unicode_v11.dart';

class Buffer {
  final TerminalState terminal;

  final int maxLines;

  final bool isAltBuffer;

  /// Characters that break selection when calling [getWordBoundary]. If null,
  /// defaults to [defaultWordSeparators].
  final Set<int>? wordSeparators;

  /// Kitty-graphics-protocol images placed in this buffer. Each buffer (main and
  /// alternate) keeps its own set so images do not leak between them.
  final GraphicsManager graphics = GraphicsManager();

  /// Shell integration (OSC 133) state of this screen.
  final semanticPrompt = SemanticPromptState();

  Buffer(
    this.terminal, {
    required this.maxLines,
    required this.isAltBuffer,
    this.wordSeparators,
  }) {
    for (int i = 0; i < terminal.viewHeight; i++) {
      lines.push(_newEmptyLine());
    }

    resetVerticalMargins();
  }

  int _cursorX = 0;

  int _cursorY = 0;

  late int _marginTop;

  late int _marginBottom;

  var _savedCursorX = 0;

  var _savedCursorY = 0;

  final _savedCursorStyle = CursorStyle();

  var _savedOriginMode = false;

  /// The origin mode [saveCursor] recorded, which DECRC restores along with
  /// the position, as in xterm.
  bool get savedOriginMode => _savedOriginMode;

  final charset = Charset();

  /// Width of the viewport in columns. Also the index of the last column.
  int get viewWidth => terminal.viewWidth;

  /// Height of the viewport in rows. Also the index of the last line.
  int get viewHeight => terminal.viewHeight;

  /// lines of the buffer. the length of [lines] should always be equal or
  /// greater than [viewHeight].
  late final lines = IndexAwareCircularBuffer<BufferLine>(maxLines);

  /// Total number of lines in the buffer. Always equal or greater than
  /// [viewHeight].
  int get height => lines.length;

  /// Horizontal position of the cursor relative to the top-left cornor of the
  /// screen, starting from 0.
  int get cursorX => _cursorX.clamp(0, terminal.viewWidth - 1);

  /// Vertical position of the cursor relative to the top-left cornor of the
  /// screen, starting from 0.
  int get cursorY => _cursorY;

  /// Whether a wrap is pending: the glyph just printed filled the row and the
  /// cursor sits past it until the next one wraps. [cursorX] reports the last
  /// column then.
  bool get isWrapPending => _cursorX >= viewWidth;

  /// Index of the first line in the scroll region.
  int get marginTop => _marginTop;

  /// Index of the last line in the scroll region.
  int get marginBottom => _marginBottom;

  /// The number of lines above the viewport.
  int get scrollBack => height - viewHeight;

  /// Vertical position of the cursor relative to the top of the buffer,
  /// starting from 0.
  int get absoluteCursorY => _cursorY + scrollBack;

  /// Absolute index of the first line in the scroll region.
  int get absoluteMarginTop => _marginTop + scrollBack;

  /// Absolute index of the last line in the scroll region.
  int get absoluteMarginBottom => _marginBottom + scrollBack;

  /// Writes data to the _terminal. Terminal sequences or special characters are
  /// not interpreted and directly added to the buffer.
  ///
  /// See also: [Terminal.write]
  void write(String text) {
    for (var char in text.runes) {
      writeChar(char);
    }
  }

  /// Writes a single character to the _terminal. Escape sequences or special
  /// characters are not interpreted and directly added to the buffer. Returns
  /// whether the character took a cell; one that joined the glyph before it,
  /// or was dropped, did not.
  ///
  /// The MonkeyMux screen model (remote/monkeymux) prints the same way, and
  /// both run the cases in its testdata/grapheme_cluster_parity.json.
  ///
  /// See also: [Terminal.writeChar]
  /// Bulk fast path for a contiguous run of printable ASCII (`0x20..0x7E`).
  void writeAsciiRun(List<int> units, int start, int end) {
    if (!charset.isAscii || terminal.insertMode) {
      for (var i = start; i < end; i++) {
        writeChar(units[i]);
      }
      return;
    }
    final style = terminal.cursor;
    final semantic = semanticPrompt.content;
    final width = viewWidth;
    var pos = start;
    while (pos < end) {
      if (_cursorX >= width) {
        if (terminal.autoWrapMode) {
          _wrapToNextLine();
        } else {
          // Without autowrap, every remaining char overwrites the last cell.
          _cursorX = width - 1;
          final line = currentLine;
          if (_cursorX > 0 && line.getWidth(_cursorX - 1) == 2) {
            line.eraseCell(_cursorX - 1, style);
          }
          if (line.anchors.isNotEmpty) {
            graphics.removePlaceholderAt(line, _cursorX);
          }
          line.setCell(_cursorX, units[end - 1], 1, style, semantic);
          _cursorX++;
          return;
        }
      }
      final line = currentLine;
      final remaining = end - pos;
      final room = width - _cursorX;
      final count = remaining < room ? remaining : room;
      // Fix up wide-glyph boundary on the left edge.
      if (_cursorX > 0 && line.getWidth(_cursorX - 1) == 2) {
        line.eraseCell(_cursorX - 1, style);
      }
      // Fix up wide-glyph boundary on the right edge (if last written cell
      // overwrites the left half of a wide glyph whose right half lies past
      // `_cursorX + count - 1`).
      final lastCol = _cursorX + count - 1;
      if (lastCol + 1 < width && line.getWidth(lastCol) == 2) {
        _blankHalf(line, lastCol + 1);
      }
      if (line.anchors.isNotEmpty) {
        graphics.removePlaceholdersInLineRange(
            line, _cursorX, _cursorX + count);
      }
      line.setAsciiRun(_cursorX, units, pos, count, style, semantic);
      _cursorX += count;
      pos += count;
    }
  }

  bool writeChar(int codePoint) {
    // Fast path for printable ASCII when no charset translation or insert mode
    // is active: width is always 1 and ASCII never continues a grapheme cluster.
    if (codePoint >= 0x20 && codePoint <= 0x7E && charset.isAscii) {
      if (_cursorX >= viewWidth) {
        if (terminal.autoWrapMode) {
          _wrapToNextLine();
        } else {
          _cursorX = viewWidth - 1;
        }
      }
      if (terminal.insertMode) {
        insertBlankChars(1);
      }
      final line = currentLine;
      if (_cursorX > 0 && line.getWidth(_cursorX - 1) == 2) {
        line.eraseCell(_cursorX - 1, terminal.cursor);
      }
      if (line.getWidth(_cursorX) == 2 && _cursorX + 1 < viewWidth) {
        _blankHalf(line, _cursorX + 1);
      }
      if (line.anchors.isNotEmpty) {
        graphics.removePlaceholderAt(line, _cursorX);
      }
      line.setCell(
        _cursorX,
        codePoint,
        1,
        terminal.cursor,
        semanticPrompt.content,
      );
      _cursorX++;
      return true;
    }

    codePoint = charset.translate(codePoint);

    final mayJoin =
        mayContinueGrapheme(codePoint) && terminal.graphemeClusterMode;
    // A pending wrap follows the glyph in the cursor's own cell, which on a
    // one-column screen is in column 0.
    if (mayJoin && _cursorX > 0 && _joinGraphemeCluster(codePoint)) {
      return false;
    }

    final cellWidth =
        mayJoin ? graphemeStartWidth(codePoint) : unicodeV11.wcwidth(codePoint);
    if (cellWidth == 0) {
      // Combining marks, variation selectors and ZWJ take no column on the
      // host. Clustering joined the ones that continue a cluster above; the
      // rest have nothing to attach to.
      if (!terminal.graphemeClusterMode) _joinZeroWidth(codePoint);
      return false;
    }
    if (_cursorX >= viewWidth) {
      // A wrap is pending. Without autowrap the glyph replaces the last one.
      if (terminal.autoWrapMode) {
        _wrapToNextLine();
      } else {
        _cursorX = viewWidth - 1;
      }
    }
    if (cellWidth == 2 && viewWidth >= 2 && _cursorX == viewWidth - 1) {
      // A wide character does not fit in the last column. Like xterm and the
      // MonkeyMux screen model, blank that cell and wrap (or, without
      // autowrap, take the last two columns) instead of splitting it across
      // rows.
      if (terminal.autoWrapMode) {
        _eraseRange(currentLine, _cursorX, _cursorX + 1);
        _wrapToNextLine();
      } else {
        _cursorX = viewWidth - 2;
      }
    }
    if (terminal.insertMode) {
      // IRM: the glyph pushes the rest of the row right, after any pending
      // wrap above, so a full row keeps its last cell.
      insertBlankChars(cellWidth);
    }

    final line = currentLine;
    // Overwriting the second half of a wide glyph blanks its first half;
    // painters skip the cell after a wide glyph, hiding this one.
    if (_cursorX > 0 && line.getWidth(_cursorX - 1) == 2) {
      line.eraseCell(_cursorX - 1, terminal.cursor);
    }
    // A narrow glyph over the first half leaves the second keeping only its
    // background, as the MonkeyMux model blanks it.
    if (cellWidth == 1 &&
        line.getWidth(_cursorX) == 2 &&
        _cursorX + 1 < viewWidth) {
      _blankHalf(line, _cursorX + 1);
    }
    graphics.removePlaceholderAt(line, _cursorX);
    line.setCell(
      _cursorX,
      codePoint,
      cellWidth,
      terminal.cursor,
      semanticPrompt.content,
    );
    _cursorX++;

    // A one-column screen has no room for the second half.
    if (cellWidth == 2 && _cursorX < viewWidth) {
      // So does a second half over the first half of another wide glyph.
      if (_cursorX + 1 < viewWidth && line.getWidth(_cursorX) == 2) {
        _blankHalf(line, _cursorX + 1);
      }
      graphics.removePlaceholderAt(line, _cursorX);
      line.setCell(_cursorX, 0, 0, terminal.cursor, semanticPrompt.content);
      _cursorX++;
    }
    return true;
  }

  /// Carries the grapheme break rules from one code point pair to the next
  /// in [_joinGraphemeCluster], kept to save an allocation per code point.
  final _graphemeBreakState = GraphemeBreakState();

  /// The column of the cell [left] cells before the cursor, at the last
  /// column while a wrap is pending, or of the wide glyph whose right half
  /// is there.
  int _glyphColumnBefore(BufferLine line, int left) {
    final column = cursorX - left;
    if (column > 0 && line.getWidth(column - 1) == 2) return column - 1;
    return column;
  }

  /// Mode 2027: joins [codePoint] to the grapheme cluster in the cell before
  /// the cursor when no cluster boundary falls between them, widening or
  /// narrowing that cell as Ghostty does. Returns false when [codePoint]
  /// starts a new cluster instead, for [writeChar] to print it.
  bool _joinGraphemeCluster(int codePoint) {
    var line = currentLine;
    // With a wrap pending, with or without autowrap, the glyph is in the
    // cursor's own cell. Ghostty instead checks, without autowrap, whether
    // the last column holds anything, which picks an old glyph there after a
    // cursor move.
    final width = viewWidth;
    var column = _cursorX >= width ? width - 1 : _cursorX - 1;
    if (column > 0 && line.getWidth(column - 1) == 2) column--;
    final base = line.getCodePoint(column);
    if (base == 0) return false;

    final extras = line.getGraphemeExtras(column);
    // Most text (letters, CJK, symbols) is class other, which only joins a
    // cluster that ends with a prepended mark (GB9b): skip the replay.
    if (graphemeClassOf(codePoint) == GraphemeClass.other &&
        graphemeClassOf(extras.isEmpty ? base : extras.last) !=
            GraphemeClass.prepend) {
      return false;
    }

    // The break rules need the state the cluster's code points leave.
    final state = _graphemeBreakState..reset();
    var last = base;
    for (final extra in extras) {
      graphemeBreak(last, extra, state);
      last = extra;
    }
    if (graphemeBreak(last, codePoint, state)) return false;
    if (extras.length >= BufferLine.maxGraphemeExtras) return true;

    switch (graphemeWidthEffect(last, codePoint)) {
      case GraphemeWidthEffect.ignore:
        return true;
      case GraphemeWidthEffect.noChange:
        break;
      case GraphemeWidthEffect.narrow:
        if (line.getWidth(column) == 2) {
          // The right half becomes an empty cell that keeps only its
          // background, as the MonkeyMux model blanks half a wide glyph.
          line.setWidth(column, 1);
          if (column + 1 < viewWidth) {
            _blankHalf(line, column + 1);
          }
          // Past the last column of a one-column screen, this is a pending
          // wrap, as after any other glyph there.
          _cursorX = column + 1;
        }
      case GraphemeWidthEffect.wide:
        if (line.getWidth(column) == 2) break;
        if (column == viewWidth - 1) {
          // No room for the right half: like a wide glyph printed in the last
          // column, the cluster moves to the next row, or stays as it is
          // without autowrap or on a one-column screen, which has no room on
          // any row.
          if (!terminal.autoWrapMode || viewWidth < 2) return true;
          graphics.removePlaceholderAt(line, column);
          line.eraseCell(column, terminal.cursor);
          _wrapToNextLine();
          line = currentLine;
          column = 0;
          graphics.removePlaceholderAt(line, column);
          line.setCell(
              column, base, 2, terminal.cursor, semanticPrompt.content);
          line.setGraphemeExtras(column, extras);
        } else {
          line.setWidth(column, 2);
        }
        // A wide glyph the right half replaces the first half of leaves its
        // own right half an empty cell with only its background, as the
        // MonkeyMux model blanks it.
        if (column + 2 < viewWidth && line.getWidth(column + 1) == 2) {
          _blankHalf(line, column + 2);
        }
        graphics.removePlaceholderAt(line, column + 1);
        line.setCell(column + 1, 0, 0, terminal.cursor, semanticPrompt.content);
        // Past the last column, this is a pending wrap.
        _cursorX = column + 2;
    }
    line.addGraphemeExtra(column, codePoint);
    return true;
  }

  /// Erases the second half at [column] of [line] of a wide glyph that lost
  /// its first, keeping only its background.
  void _blankHalf(BufferLine line, int column) {
    line.eraseCell(column, CursorStyle(background: line.getBackground(column)));
  }

  /// Mode 2027 reset: joins the zero-width [codePoint] to the glyph before
  /// the cursor, without changing its width. An emoji variation selector
  /// joins only an emoji.
  void _joinZeroWidth(int codePoint) {
    final left = isWrapPending ? 0 : 1;
    if (cursorX < left) return;
    final line = currentLine;
    final column = _glyphColumnBefore(line, left);
    final base = line.getCodePoint(column);
    if (base == 0) return;
    if (isEmojiVariationSelector(codePoint) && !isExtendedPictographic(base)) {
      return;
    }
    if (line.getGraphemeExtras(column).length >= BufferLine.maxGraphemeExtras) {
      return;
    }
    line.addGraphemeExtra(column, codePoint);
  }

  /// Autowrap: moves to the start of the next line, which continues this one.
  void _wrapToNextLine() {
    index();
    setCursorX(0);
    // On a one-row alternate screen the line it continues has scrolled away
    // for good, and a line continues nothing then, as in the MonkeyMux
    // screen model.
    currentLine.isWrapped = !isAltBuffer || viewHeight > 1;
  }

  /// The line at the current cursor position.
  BufferLine get currentLine {
    return lines[absoluteCursorY];
  }

  /// Erases the viewport from the cursor position to the end of the buffer,
  /// including the cursor position.
  void eraseDisplayFromCursor() {
    eraseLineFromCursor();

    for (var i = absoluteCursorY + 1; i < height; i++) {
      final line = lines[i];
      line.isWrapped = false;
      line.semanticPrompt = SemanticPromptRow.none;
      _eraseRange(line, 0, viewWidth);
    }
  }

  /// Erases the viewport from the top-left corner to the cursor, including the
  /// cursor.
  void eraseDisplayToCursor() {
    eraseLineToCursor();

    for (var i = 0; i < _cursorY; i++) {
      final line = lines[i + scrollBack];
      line.isWrapped = false;
      line.semanticPrompt = SemanticPromptRow.none;
      _eraseRange(line, 0, viewWidth);
    }
  }

  /// Erases the whole viewport.
  void eraseDisplay() {
    resetWrap();
    for (var i = 0; i < viewHeight; i++) {
      final line = lines[i + scrollBack];
      line.isWrapped = false;
      line.semanticPrompt = SemanticPromptRow.none;
      _eraseRange(line, 0, viewWidth);
    }
  }

  /// Erases the line from the cursor to the end of the line, including the
  /// cursor position.
  void eraseLineFromCursor() {
    resetWrap();
    currentLine.isWrapped = false;
    _eraseRange(currentLine, cursorX, viewWidth);
  }

  /// Erases the line from the start of the line to the cursor, including the
  /// cursor.
  void eraseLineToCursor() {
    resetWrap();
    currentLine.isWrapped = false;
    _eraseRange(currentLine, 0, cursorX + 1);
  }

  /// Erases the line at the current cursor position.
  void eraseLine() {
    resetWrap();
    currentLine.isWrapped = false;
    _eraseRange(currentLine, 0, viewWidth);
  }

  /// Erases [count] cells starting at the cursor position.
  void eraseChars(int count) {
    resetWrap();
    final start = cursorX;
    _eraseRange(currentLine, start, start + count);
  }

  void _eraseRange(BufferLine line, int start, int end) {
    graphics.removePlaceholdersInLineRange(line, start, end);
    line.eraseRange(
      start,
      end,
      terminal.cursor,
      preservedAnchors: graphics.physicalPlacementAnchorsInLine(line),
    );
  }

  void scrollDown(int lines) {
    final top = absoluteMarginTop;
    final bottom = absoluteMarginBottom;
    final regionHeight = bottom - top + 1;
    if (regionHeight <= 0) return;
    final count = lines < regionHeight ? lines : regionHeight;
    if (count <= 0) return;
    final images = _beginImageScroll(top, bottom, count);
    for (var i = bottom - count + 1; i <= bottom; i++) {
      graphics.removeGraphicsAnchoredToLine(this.lines[i]);
    }
    final reordered = <BufferLine>[
      for (var i = 0; i < count; i++) _newErasedLine(),
      for (var i = top; i <= bottom - count; i++) this.lines[i],
    ];
    this.lines.reassignRange(top, reordered);
    graphics.endRegionScroll(this.lines, images);
    _endContinuation(top + count);
    _endContinuation(bottom + 1);
  }

  /// Marks the line at [index], if any, as no longer continuing the line
  /// above it. A row a scroll or line insertion or deletion moves next to a
  /// different row is a line of its own; keeping the flag made the next
  /// reflow join it to whatever now sits above it.
  void _endContinuation(int index) {
    if (index >= 0 && index < lines.length) {
      lines[index].isWrapped = false;
    }
  }

  /// Scrolls the region up by [lines] rows. On the main screen a region whose
  /// top margin is the first row feeds the scrollback, exactly as xterm does
  /// (top_marg == 0) for both IND and `CSI S`: each row leaving the region is
  /// kept as history by inserting a blank line just below the bottom margin,
  /// which shifts the region's rows up by one while every row underneath
  /// keeps its screen position, because the viewport is the last [viewHeight]
  /// lines of the buffer. The bottom margin does not matter: ratatui's inline
  /// viewport (the Codex CLI) pushes transcript lines out of a `CSI 1 ; N r`
  /// region above the viewport and relies on them landing in the scrollback.
  /// Scrolling that region in place instead discards them, so the transcript
  /// can never be scrolled back to. A region that starts below the first row,
  /// and the alternate screen, scroll their own rows and nothing enters the
  /// scrollback. The MonkeyMux screen model applies the same rule so a frame
  /// it renders carries the same history.
  void scrollUp(int lines) {
    final top = absoluteMarginTop;
    final bottom = absoluteMarginBottom;
    final regionHeight = bottom - top + 1;
    if (regionHeight <= 0) return;
    final count = lines < regionHeight ? lines : regionHeight;
    if (count <= 0) return;
    if (_marginTop == 0 && !isAltBuffer) {
      var evicted = false;
      for (var i = 0; i < count; i++) {
        if (this.lines.isFull) {
          graphics.removeGraphicsAnchoredToLine(this.lines[0]);
          evicted = true;
        }
        this.lines.insert(absoluteMarginBottom + 1, _newErasedLine());
      }
      // The oldest line kept continues nothing once the one before it is
      // dropped, as when the MonkeyMux screen model trims its scrollback.
      if (evicted) _endContinuation(0);
      _endContinuation(absoluteMarginBottom + 1);
      return;
    }
    final images = _beginImageScroll(top, bottom, -count);
    for (var i = top; i < top + count; i++) {
      graphics.removeGraphicsAnchoredToLine(this.lines[i]);
    }
    final reordered = <BufferLine>[
      for (var i = top + count; i <= bottom; i++) this.lines[i],
      for (var i = 0; i < count; i++) _newErasedLine(),
    ];
    this.lines.reassignRange(top, reordered);
    graphics.endRegionScroll(this.lines, images);
    _endContinuation(top);
    _endContinuation(bottom + 1);
  }

  /// Lets Kitty images in the scroll region move with its text, clipped to the
  /// region; see [GraphicsManager.beginRegionScroll].
  GraphicsRegionScroll? _beginImageScroll(int top, int bottom, int delta) =>
      graphics.beginRegionScroll(
        lines,
        top: top,
        bottom: bottom,
        delta: delta,
        hasMargins: _marginTop != 0 || _marginBottom != viewHeight - 1,
      );

  /// https://vt100.net/docs/vt100-ug/chapter3.html#IND IND – Index
  ///
  /// ESC D
  ///
  /// [index] causes the active position to move downward one line without
  /// changing the column position. If the active position is at the bottom
  /// margin, a scroll up is performed.
  void index() {
    resetWrap();
    if (isInVerticalMargin) {
      if (_cursorY == _marginBottom) {
        // [scrollUp] decides whether the departing row becomes history.
        scrollUp(1);
      } else {
        moveCursorY(1);
      }
      semanticPrompt.afterIndex(currentLine);
      return;
    }

    // Outside the scroll region the cursor moves down until the last row and
    // nothing scrolls, as in xterm and the MonkeyMux screen model.
    if (_cursorY < viewHeight - 1) {
      moveCursorY(1);
    }
    semanticPrompt.afterIndex(currentLine);
  }

  void lineFeed() {
    index();
    if (terminal.lineFeedMode) {
      setCursorX(0);
    }
  }

  /// https://terminalguide.namepad.de/seq/a_esc_cm/
  void reverseIndex() {
    resetWrap();
    if (isInVerticalMargin) {
      if (_cursorY == _marginTop) {
        scrollDown(1);
      } else {
        moveCursorY(-1);
      }
    } else {
      moveCursorY(-1);
    }
  }

  void cursorGoForward() {
    _cursorX = min(_cursorX + 1, viewWidth);
  }

  void setCursorX(int cursorX) {
    _cursorX = cursorX.clamp(0, viewWidth - 1);
  }

  /// Moves the cursor [offset] columns. A pending wrap counts from the last
  /// column, so BS and CUB from it land where they do in xterm.
  void moveCursorX(int offset) {
    setCursorX(cursorX + offset);
  }

  /// Moves the cursor [offset] rows. A cursor inside the scroll region stops
  /// at the margin it moves toward, as in xterm and the MonkeyMux screen
  /// model; one outside it can reach any row.
  void moveCursorY(int offset) {
    resetWrap();
    var minY = 0;
    var maxY = viewHeight - 1;
    if (isInVerticalMargin) {
      if (offset < 0) minY = _marginTop;
      if (offset > 0) maxY = _marginBottom;
    }
    _cursorY = (_cursorY + offset).clamp(minY, maxY);
  }

  /// Moves the cursor to column [cursorX] of row [cursorY], which counts from
  /// the top margin and stays inside the scroll region in origin mode.
  void setCursor(int cursorX, int cursorY) {
    var minY = 0;
    var maxY = viewHeight - 1;

    if (terminal.originMode) {
      cursorY += _marginTop;
      minY = _marginTop;
      maxY = _marginBottom;
    }

    _cursorX = cursorX.clamp(0, viewWidth - 1);
    _cursorY = cursorY.clamp(minY, maxY);
  }

  /// Save cursor position, origin mode, charmap and text attributes.
  void saveCursor() {
    _savedCursorX = _cursorX;
    _savedCursorY = _cursorY;
    _savedCursorStyle.foreground = terminal.cursor.foreground;
    _savedCursorStyle.background = terminal.cursor.background;
    _savedCursorStyle.attrs = terminal.cursor.attrs;
    _savedCursorStyle.underlineColor = terminal.cursor.underlineColor;
    _savedOriginMode = terminal.originMode;
    charset.save();
  }

  /// Restore cursor position, charmap and text attributes.
  void restoreCursor() {
    // [resize] keeps the saved coordinates inside the grid, so these clamps are
    // defensive: a saved position must never be able to put [absoluteCursorY]
    // past the end of [lines], which would throw on the next write.
    //
    // The horizontal clamp deliberately allows [viewWidth] itself. That is this
    // buffer's pending-wrap state (see [writeChar] and [cursorGoForward]), and
    // DECRC restores it along with the column, so clamping to `viewWidth - 1`
    // here would silently drop the deferred wrap.
    _cursorX = _savedCursorX.clamp(0, viewWidth);
    _cursorY = _savedCursorY.clamp(0, viewHeight - 1);
    terminal.cursor.foreground = _savedCursorStyle.foreground;
    terminal.cursor.background = _savedCursorStyle.background;
    terminal.cursor.attrs = _savedCursorStyle.attrs;
    terminal.cursor.underlineColor = _savedCursorStyle.underlineColor;
    charset.restore();
  }

  /// Returns the DECSC saved-cursor state to its power-up value: home position
  /// and default rendition. Used by RIS and DECSTR, both of which reset the
  /// saved cursor.
  ///
  /// The saved character set lives in [charset] and is reset by
  /// [Charset.reset].
  void resetSavedCursor() {
    _savedCursorX = 0;
    _savedCursorY = 0;
    _savedCursorStyle.reset();
    _savedOriginMode = false;
  }

  /// Puts the cursor where [other]'s is, pending wrap included. Switching
  /// screens with modes 47, 1047 and 1049 leaves the cursor where it was, as
  /// in xterm, though each screen keeps its own.
  void takeCursorFrom(Buffer other) {
    _cursorX = other._cursorX;
    _cursorY = other._cursorY;
  }

  /// Sets the vertical scrolling margin to [top] and [bottom].
  /// Both values must be between 0 and [viewHeight] - 1.
  void setVerticalMargins(int top, int bottom) {
    _marginTop = top.clamp(0, viewHeight - 1);
    _marginBottom = bottom.clamp(0, viewHeight - 1);

    _marginTop = min(_marginTop, _marginBottom);
    _marginBottom = max(_marginTop, _marginBottom);
  }

  bool get isInVerticalMargin {
    return _cursorY >= _marginTop && _cursorY <= _marginBottom;
  }

  void resetVerticalMargins() {
    setVerticalMargins(0, viewHeight - 1);
  }

  void deleteChars(int count) {
    resetWrap();
    final start = cursorX;
    count = min(count, viewWidth - start);
    currentLine.removeCells(start, count, terminal.cursor);
  }

  /// Remove all lines above the top of the viewport.
  void clearScrollback() {
    if (height > viewHeight) {
      graphics.removePlacementsInRows(0, scrollBack - 1);
      for (var row = 0; row < scrollBack; row++) {
        graphics.removeGraphicsAnchoredToLine(lines[row]);
      }
      lines.trimStart(scrollBack);
    }
    // The top line continues nothing now, as in the MonkeyMux screen model,
    // also when a buffer one screen tall already dropped the line above it.
    lines[0].isWrapped = false;
  }

  /// Clears the viewport and scrollback buffer. Then fill with empty lines.
  void clear() {
    graphics.clear();
    lines.clear();
    for (int i = 0; i < viewHeight; i++) {
      lines.push(_newEmptyLine());
    }
  }

  /// Ends a pending wrap, leaving the cursor on the last column. xterm's
  /// ResetWrap: every cursor move, erase and line or character edit does
  /// this, so the glyph after one lands on the last column, not the next
  /// row. The MonkeyMux screen model does the same.
  void resetWrap() {
    _cursorX = cursorX;
  }

  /// ICH. Like xterm, it drops a pending wrap.
  void insertBlankChars(int count) {
    resetWrap();
    currentLine.insertCells(_cursorX, count, terminal.cursor);
  }

  void insertLines(int count) {
    if (!isInVerticalMargin) {
      return;
    }

    setCursorX(0);

    // Number of lines from the cursor to the bottom of the scrollable region
    // including the cursor itself.
    final linesBelow = absoluteMarginBottom - absoluteCursorY + 1;

    // Number of empty lines to insert.
    final linesToInsert = min(count, linesBelow);

    // Number of lines to move up.
    final linesToMove = linesBelow - linesToInsert;

    for (var i = 0; i < linesToMove; i++) {
      final index = absoluteMarginBottom - i;
      graphics.removeGraphicsAnchoredToLine(lines[index]);
      lines[index] = lines.swap(index - linesToInsert, _newErasedLine());
    }

    for (var i = linesToMove; i < linesToInsert; i++) {
      final index = absoluteCursorY + i;
      graphics.removeGraphicsAnchoredToLine(lines[index]);
      lines[index] = _newErasedLine();
    }
    _endContinuation(absoluteCursorY + linesToInsert);
    _endContinuation(absoluteMarginBottom + 1);
  }

  /// Remove [count] lines starting at the current cursor position. Lines below
  /// the removed lines are shifted up. This only affects the scrollable region.
  /// Lines outside the scrollable region are not affected.
  void deleteLines(int count) {
    if (!isInVerticalMargin) {
      return;
    }

    setCursorX(0);

    count = min(count, absoluteMarginBottom - absoluteCursorY + 1);

    for (var i = absoluteCursorY; i < absoluteCursorY + count; i++) {
      graphics.removeGraphicsAnchoredToLine(lines[i]);
    }
    final reordered = <BufferLine>[
      for (var i = absoluteCursorY + count; i <= absoluteMarginBottom; i++)
        lines[i],
      for (var i = 0; i < count; i++) _newErasedLine(),
    ];
    lines.reassignRange(absoluteCursorY, reordered);
    _endContinuation(absoluteCursorY);
    _endContinuation(absoluteMarginBottom + 1);
  }

  void resize(int oldWidth, int oldHeight, int newWidth, int newHeight) {
    final cursorYBefore = _cursorY;
    // 1. Adjust the height.
    if (newHeight > oldHeight) {
      // Grow larger. Rows come back from the scrollback above the content
      // while the content reaches the bottom row: the cursor is on it, or
      // something was written there, such as an inline app's footer under its
      // input line, which then stays at the bottom when the keyboard closes.
      // Otherwise blank rows go below, as Ghostty and xterm.js add them when
      // the cursor is above the bottom row, so a screen cleared at the prompt
      // doesn't come back above it. The MonkeyMux screen model applies the
      // same rule (resizeMainRows), so only text counts: the model doesn't
      // know where an image was placed.
      final pullScrollback = _cursorY >= oldHeight - 1 ||
          lines[lines.length - 1].getTrimmedLength() != 0;
      for (var i = 0; i < newHeight - oldHeight; i++) {
        if (pullScrollback && newHeight <= lines.length) {
          _cursorY++;
        } else {
          if (lines.isFull) {
            graphics.removeGraphicsAnchoredToLine(lines[0]);
          }
          lines.push(_newEmptyLine(newWidth));
        }
      }
    } else {
      // Shrink smaller.
      //
      // Two ways to lose a row, and only one of them is lossless. Dropping the
      // last buffer line keeps the viewport anchored where it is but destroys
      // whatever that line held; scrolling the viewport down one row (which is
      // what decrementing the cursor does, since the viewport top is derived
      // from lines.length - viewHeight) pushes the top row into scrollback and
      // keeps every line. Prefer discarding trailing blank rows, then scrolling,
      // and only drop a line with content when the cursor has nowhere left to
      // go.
      //
      // The naive "pop unless the cursor would fall off the bottom" rule ate
      // content on every shrink step for full-screen TUIs that park the cursor
      // above their own footer (Copilot CLI, Claude Code): the keyboard-open
      // animation resizes a dozen times, and each step deleted another row the
      // TUI still believed it owned, desynchronising its cursor-relative
      // repaints from the buffer.
      //
      // None of that holds on the alternate screen, which has no scrollback: a
      // row pushed above the viewport is deleted outright by the
      // `clearScrollback()` that follows every resize. So there the choice is
      // not lossless-vs-destructive, it is only *which* rows to destroy — and
      // the answer has to be whichever ones the host destroys, because the
      // client is mirroring a remote grid and a TUI repaints against the host's
      // row indices. tmux (`screen_resize_y`, with `GRID_HISTORY` cleared for
      // the alternate grid by `screen_alternate_on`) gives up the rows *below*
      // the cursor first, blank or not, and only once the cursor has nothing
      // left below it deletes from the top, moving the cursor up with them.
      //
      // Preferring blank rows there — refusing to drop a TUI's non-blank footer
      // and taking the row off the top instead — diverges from the host by
      // exactly the number of rows the app keeps under its cursor, on every one
      // of the dozen steps an Android keyboard animation produces. The frame
      // then sits at an offset the app never applies, so its cursor-relative
      // repaints land on the wrong rows and leave stale bands behind.
      //
      // Neither dropping the last line nor scrolling moves the cursor off its
      // line, so the line is fixed for the whole loop. [absoluteCursorY] is
      // not: [viewHeight] keeps the old height until the resize ends, so after
      // each scroll step it names the line above the cursor's, and the next
      // step would drop the cursor's own empty row and leave the cursor on the
      // content above it.
      final cursorLine = absoluteCursorY;
      for (var i = 0; i < oldHeight - newHeight; i++) {
        final lastIndex = lines.length - 1;
        if (isAltBuffer) {
          if (lastIndex <= 0) {
            break;
          }
          if (lastIndex > _cursorY) {
            // The host gives up rows below the cursor first. Remove graphics
            // before detaching their anchors so stale placements cannot keep
            // decoded images alive after the row is gone.
            graphics.removePlacementsInRows(lastIndex, lastIndex);
            graphics.removeGraphicsAnchoredToLine(lines[lastIndex]);
            lines.pop();
          } else if (_cursorY > 0) {
            // Once no rows remain below the cursor, the no-history host drops
            // rows from the top and moves the cursor up with them. Commit that
            // trim here instead of deferring it to clearScrollback(): resize
            // runs for the inactive alt buffer too, where clearScrollback()
            // would otherwise never run and the discarded rows could reappear.
            graphics.removePlacementsInRows(0, 0);
            graphics.removeGraphicsAnchoredToLine(lines[0]);
            lines.trimStart(1);
            lines[0].isWrapped = false;
            _cursorY--;
          } else {
            graphics.removePlacementsInRows(lastIndex, lastIndex);
            graphics.removeGraphicsAnchoredToLine(lines[lastIndex]);
            lines.pop();
          }
          continue;
        }
        final canDropLast = lastIndex > cursorLine;
        if (canDropLast && _isReclaimableRow(lastIndex)) {
          graphics.removeGraphicsAnchoredToLine(lines[lastIndex]);
          lines.pop();
        } else if (_cursorY > 0) {
          _cursorY--;
        } else if (canDropLast) {
          graphics.removeGraphicsAnchoredToLine(lines[lastIndex]);
          lines.pop();
        }
      }
    }

    // The cursor's cell before it is clamped, past the last column when a
    // wrap is pending, for a reflow to carry along.
    final cursorCellX = min(_cursorX, oldWidth);

    // The saved cursor moves with the rows the height change scrolled, as the
    // cursor did; it is what ?1049l restores after an alternate-screen app,
    // and clamping it alone put the shell's prompt back on the wrong row after
    // the keyboard opened and closed under vim. The MonkeyMux screen model
    // moves it the same way.
    _savedCursorY += _cursorY - cursorYBefore;

    // Ensure cursor is within the screen.
    _cursorX = _cursorX.clamp(0, newWidth - 1);
    _cursorY = _cursorY.clamp(0, newHeight - 1);
    _savedCursorX = _savedCursorX.clamp(0, newWidth - 1);
    _savedCursorY = _savedCursorY.clamp(0, newHeight - 1);

    // 2. Adjust the width.
    if (newWidth != oldWidth) {
      if (terminal.reflowEnabled && !isAltBuffer) {
        // The cursor stays on its cell, as in most reflowing terminals, rather
        // than on its screen row. An application that redraws after a resize
        // by moving up over what it drew counts the rows its output takes once
        // rewrapped, from the cell it left the cursor on; keeping the row
        // instead moved that redraw onto the wrong rows and left part of the
        // old picture behind. The anchor travels with its cell through
        // [reflow]; one left on a line the reflow drops keeps the row, as does
        // a buffer holding fewer lines than the screen has rows.
        final cursorLine = _cursorY + lines.length - newHeight;
        final cursorAnchor = cursorLine >= 0 && cursorLine < lines.length
            ? lines[cursorLine].createAnchor(cursorCellX)
            : null;
        // A cursor right after its line's text, or with a wrap pending, is
        // where printing that text at the new width leaves it.
        final cursorFollowsText = cursorAnchor != null &&
            (cursorCellX >= oldWidth ||
                cursorCellX == lines[cursorLine].getTrimmedLength(oldWidth));
        final reflowResult = reflow(lines, oldWidth, newWidth);

        while (reflowResult.length < newHeight) {
          reflowResult.add(_newEmptyLine(newWidth));
        }

        final retainedStart = max(0, reflowResult.length - lines.maxLength);
        final retainedLines = HashSet<BufferLine>.identity()
          ..addAll(reflowResult.skip(retainedStart));
        for (var row = 0; row < lines.length; row++) {
          final line = lines[row];
          if (!retainedLines.contains(line)) {
            graphics.removeGraphicsAnchoredToLine(line);
          }
        }
        lines.replaceWith(reflowResult);
        if (cursorAnchor != null && cursorAnchor.attached) {
          final row = cursorAnchor.y - (lines.length - newHeight);
          _cursorY = row.clamp(0, newHeight - 1);
          // Past the last column a wrap is pending only for a cursor that
          // follows its text, which now fills the row, and only with
          // autowrap on; any other cursor the new edge cut short sits on
          // the last column.
          _cursorX = cursorAnchor.x.clamp(
            0,
            cursorFollowsText && terminal.autoWrapMode
                ? newWidth
                : newWidth - 1,
          );
        }
        cursorAnchor?.dispose();
      } else {
        lines.forEach((item) => item.resize(newWidth));
      }
    }
  }

  /// Whether the row at [index] carries nothing worth keeping, so a shrink can
  /// reclaim it instead of scrolling.
  ///
  /// Deliberately measures the line's whole retained capacity rather than the
  /// visible width. When reflow is off (and always on the alt buffer) a width
  /// shrink keeps the cells past the new width so they reappear on the way back
  /// out, so a row can look empty across the visible columns while still
  /// holding text. Measuring only the visible width would call that row blank
  /// and pop it, destroying cells the non-reflowing contract promises to keep.
  ///
  /// A row holding a Kitty physical placement is likewise not blank even with
  /// no code points at all: the image hangs off a [CellAnchor] on the line, so
  /// popping the line detaches the anchor and loses the image. In-flight
  /// decodes count too — their anchor is registered before the image arrives.
  bool _isReclaimableRow(int index) {
    if (lines[index].getTrimmedLength() != 0) {
      return false;
    }
    return graphics.physicalPlacementAnchorsInLine(lines[index]).isEmpty;
  }

  /// Create a new [CellAnchor] at the specified [x] and [y] coordinates.
  CellAnchor createAnchor(int x, int y) {
    return lines[y].createAnchor(x);
  }

  /// Create a new [CellAnchor] at the specified [x] and [y] coordinates.
  CellAnchor createAnchorFromOffset(CellOffset offset) {
    return lines[offset.y].createAnchor(offset.x);
  }

  CellAnchor createAnchorFromCursor() {
    return createAnchor(cursorX, absoluteCursorY);
  }

  /// Create a new empty [BufferLine] with the current [viewWidth] if [width]
  /// is not specified.
  BufferLine _newEmptyLine([int? width]) {
    final line = BufferLine(width ?? viewWidth);
    return line;
  }

  /// A blank line for a scroll or a line insertion or deletion to bring in,
  /// erased in the current background as xterm.js, Ghostty and the MonkeyMux
  /// screen model fill it (BCE).
  BufferLine _newErasedLine() {
    final line = _newEmptyLine();
    final style = terminal.cursor;
    if (style.background != 0) {
      for (var i = 0; i < viewWidth; i++) {
        line.eraseCell(i, style);
      }
    }
    return line;
  }

  static final defaultWordSeparators = <int>{
    0,
    r' '.codeUnitAt(0),
    r'.'.codeUnitAt(0),
    r':'.codeUnitAt(0),
    r'-'.codeUnitAt(0),
    r'\'.codeUnitAt(0),
    r'"'.codeUnitAt(0),
    r'*'.codeUnitAt(0),
    r'+'.codeUnitAt(0),
    r'/'.codeUnitAt(0),
  };

  BufferRangeLine? getWordBoundary(CellOffset position) {
    var separators = wordSeparators ?? defaultWordSeparators;
    if (position.y >= lines.length) {
      return null;
    }

    var line = lines[position.y];
    var start = position.x;
    var end = position.x;

    // The second half of a wide character holds no code point of its own.
    int charAt(int x) =>
        line.getCodePoint(x > 0 && line.getWidth(x - 1) == 2 ? x - 1 : x);

    do {
      if (start == 0) {
        break;
      }
      final char = charAt(start - 1);
      if (separators.contains(char)) {
        break;
      }
      start--;
    } while (true);

    do {
      if (end >= viewWidth) {
        break;
      }
      final char = charAt(end);
      if (separators.contains(char)) {
        break;
      }
      end++;
    } while (true);

    if (start == end) {
      return null;
    }

    return BufferRangeLine(
      CellOffset(start, position.y),
      CellOffset(end, position.y),
    );
  }

  /// Get the plain text content of the buffer including the scrollback.
  /// Accepts an optional [range] to get a specific part of the buffer.
  String getText([BufferRange? range]) {
    range ??= BufferRangeLine(
      CellOffset(0, 0),
      CellOffset(viewWidth, height - 1),
    );

    range = range.normalized;

    final builder = StringBuffer();

    for (var segment in range.toSegments()) {
      if (segment.line < 0 || segment.line >= height) {
        continue;
      }
      final line = lines[segment.line];
      if (!(segment.line == range.begin.y ||
          segment.line == 0 ||
          line.isWrapped)) {
        builder.write("\n");
      }
      builder.write(line.getText(segment.start, segment.end));
    }

    return builder.toString();
  }

  /// Returns a debug representation of the buffer.
  @override
  String toString() {
    final builder = StringBuffer();
    final lineNumberLength = lines.length.toString().length;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];

      builder.write('${i.toString().padLeft(lineNumberLength)}: |${lines[i]}|');

      if (line.isWrapped) {
        builder.write(' (⏎)');
      }

      builder.write('\n');
    }

    return builder.toString();
  }
}
