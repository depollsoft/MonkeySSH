import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show Float32List;
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart' as monkey_themes;
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_system_sections.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:monkeyssh/presentation/widgets/terminal_glyph_texture.dart';
import 'package:xterm/xterm.dart';

const _screen = Size(1050, 840);

/// How much a colour may be off because it is worked out in other steps.
const _rounding = 8;

/// Text of every kind the texture draws, and every kind it must leave alone.
const _mixedText =
    'plain text, 0123456789 fgjpqy |{}[]\r\n'
    '\x1b[1mbold\x1b[0m \x1b[3mitalic\x1b[0m \x1b[1;3mboth\x1b[0m '
    '\x1b[8mhidden\x1b[0m\r\n'
    '┌──────┬──────┐\r\n│ box  │ side │\r\n└──────┴──────┘\r\n'
    '漢字　かな 한국어\r\n'
    '\x1b[9mstruck\x1b[0m and \x1b[53moverlined\x1b[0m\r\n'
    'e\u0301 👩‍💻 ⚠️ clusters\r\n'
    '✔ wide in one cell ⬜ 🚀\r\n'
    '█▀▄▌▐░▒▓ blocks\r\n'
    '\x1b[4munderlined\x1b[0m \x1b[4:3mcurly\x1b[0m after\r\n';

const _colouredText =
    '\x1b[2mfaint\x1b[0m \x1b[7minverse\x1b[0m plain\r\n'
    '\x1b[31mred \x1b[38;2;10;200;90mtruecolor \x1b[44mon blue\x1b[0m\r\n'
    '\x1b[1;33m┌──\x1b[0m \x1b[95m漢字\x1b[0m\r\n';

/// Skia, and Impeller on a desktop, make the edges of letters heavier or lighter
/// by the colour of the text. The letters in the texture are white, so only white
/// text comes out the same.
const _whiteText = TerminalTheme(
  cursor: Color(0xFFAEAFAD),
  selection: Color(0x80AEAFAD),
  foreground: Color(0xFFFFFFFF),
  background: Color(0xFF1E1E1E),
  black: Color(0xFF000000),
  red: Color(0xFFCD3131),
  green: Color(0xFF0DBC79),
  yellow: Color(0xFFE5E510),
  blue: Color(0xFF2472C8),
  magenta: Color(0xFFBC3FBC),
  cyan: Color(0xFF11A8CD),
  white: Color(0xFFE5E5E5),
  brightBlack: Color(0xFF666666),
  brightRed: Color(0xFFF14C4C),
  brightGreen: Color(0xFF23D18B),
  brightYellow: Color(0xFFF5F543),
  brightBlue: Color(0xFF3B8EEA),
  brightMagenta: Color(0xFFD670D6),
  brightCyan: Color(0xFF29B8DB),
  brightWhite: Color(0xFFFFFFFF),
  searchHitBackground: Color(0xFFFFFF2B),
  searchHitBackgroundCurrent: Color(0xFF31FF26),
  searchHitForeground: Color(0xFF000000),
);

/// Phones draw with Impeller, CI does not. After an upgrade of Flutter run
/// `flutter test --enable-impeller --plain-name terminal_glyph_texture
/// test/widget/widget_bundle_4_test.dart`: a failure there means that Impeller
/// now places or draws glyphs in another way than the texture.
void registerWidgetTerminalGlyphTextureTests() {
  group('terminal_glyph_texture', () {
    setUpAll(() async {
      final loader = FontLoader('JetBrains Mono');
      for (final name in ['JetBrainsMono', 'JetBrainsMono-Italic']) {
        final bytes = File('assets/fonts/$name.ttf').readAsBytesSync();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
      }
      await loader.load();
    });

    Future<void> show(
      WidgetTester tester,
      Terminal terminal, {
      required bool texture,
      double pixelRatio = 2.625,
      double fontSize = 14,
      double textScale = 1,
      TerminalTheme theme = _whiteText,
      Offset at = Offset.zero,
      double zoom = 1,
      // The view stretches to the full width once it is built again.
      int frames = 3,
    }) async {
      tester.view.physicalSize = _screen;
      tester.view.devicePixelRatio = pixelRatio;
      addTearDown(tester.view.reset);
      for (var i = 0; i < frames; i++) {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            home: Padding(
              padding: EdgeInsets.only(left: at.dx, top: at.dy),
              child: Transform.scale(
                scale: zoom,
                child: MonkeyTerminalView(
                  terminal,
                  readOnly: true,
                  theme: theme,
                  textScaler: TextScaler.linear(textScale),
                  textStyle: TerminalStyle(
                    fontFamily: 'JetBrains Mono',
                    fontSize: fontSize,
                  ),
                  useGlyphTexture: texture,
                ),
              ),
            ),
          ),
        );
      }
    }

    MonkeyRenderTerminal renderTerminal(WidgetTester tester) => tester
        .state<MonkeyTerminalViewState>(find.byType(MonkeyTerminalView))
        .renderTerminal;

    TerminalGlyphTexture textureOf(WidgetTester tester) =>
        renderTerminal(tester).glyphTexture!;

    /// Lets the texture take in everything on the screen.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; textureOf(tester).isBusy; i++) {
        expect(i, lessThan(400), reason: 'the texture is never done');
        await tester.pump(const Duration(milliseconds: 60));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
    }

    Future<Uint8List> pixels(WidgetTester tester) async =>
        (await tester.runAsync(() async {
          final view = tester.binding.renderViews.single;
          final layer = view.debugLayer! as OffsetLayer;
          final image = await layer.toImage(Offset.zero & _screen);
          final data = await image.toByteData();
          image.dispose();
          return data!.buffer.asUint8List();
        }))!;

    /// Expects the screen to be the one that is drawn without a texture. A
    /// letter that is missing or in another place is off by the whole contrast.
    void expectSame(
      Uint8List actual,
      Uint8List expected,
      String what, {
      int tolerance = _rounding,
    }) {
      var off = 0;
      var worst = 0;
      for (var i = 0; i < expected.length; i++) {
        final difference = (actual[i] - expected[i]).abs();
        worst = math.max(worst, difference);
        if (difference > tolerance) off++;
      }
      expect(off, 0, reason: '$what: $off values differ, by up to $worst');
    }

    Terminal terminalWith(String text) => Terminal()..write(text);

    for (final pixelRatio in [1.0, 2.0, 2.625, 2.75, 3.0]) {
      testWidgets('draws the same screen as without it at $pixelRatio', (
        tester,
      ) async {
        final terminal = terminalWith(_mixedText);
        await show(tester, terminal, texture: false, pixelRatio: pixelRatio);
        expect(renderTerminal(tester).glyphTexture, isNull);
        final expected = await pixels(tester);

        await show(tester, terminal, texture: true, pixelRatio: pixelRatio);
        expect(textureOf(tester).rowsDrawn, 0);
        expectSame(await pixels(tester), expected, 'before the texture');

        await settle(tester);
        final texture = textureOf(tester);
        expect(texture.rowsDrawn, greaterThan(5));
        expect(texture.rowsLeft, greaterThanOrEqualTo(3));
        expectSame(await pixels(tester), expected, 'from the texture');
      });
    }

    testWidgets('leaves a screen of 408 dots per inch to the painter', (
      tester,
    ) async {
      final terminal = terminalWith(_mixedText);
      await show(tester, terminal, texture: false, pixelRatio: 2.55);
      final expected = await pixels(tester);
      await show(tester, terminal, texture: true, pixelRatio: 2.55);
      await settle(tester);
      expect(textureOf(tester).rowsDrawn, 0);
      expect(textureOf(tester).bytes, 0);
      expectSame(await pixels(tester), expected, 'every row');
    });

    testWidgets('leaves a terminal that is zoomed to the painter', (
      tester,
    ) async {
      final terminal = terminalWith('some\r\n\r\n   \r\ntext');
      await show(tester, terminal, texture: true);
      await settle(tester);
      final texture = textureOf(tester);
      expect((texture.rowsDrawn, texture.rowsLeft), (2, 0));
      final bytes = texture.bytes;

      await show(tester, terminal, texture: true, zoom: 1.5);
      expect((texture.rowsDrawn, texture.rowsLeft), (0, 2));
      await show(tester, terminal, texture: true);
      expect((texture.rowsDrawn, texture.rowsLeft), (2, 0));
      expect(texture.bytes, bytes);
    });

    testWidgets('draws text in its own colours', (tester) async {
      final terminal = terminalWith(_colouredText);
      await show(tester, terminal, texture: false);
      final expected = await pixels(tester);
      await show(tester, terminal, texture: true);
      await settle(tester);
      expect(textureOf(tester).rowsLeft, 0);
      expectSame(await pixels(tester), expected, 'colours', tolerance: 90);
    });

    testWidgets('draws text in one call instead of one for each run', (
      tester,
    ) async {
      final terminal = terminalWith(
        [for (var i = 0; i < 12; i++) '\x1b[3${i % 7}mrow $i of text']
            .join('\r\n'),
      );
      int count(Symbol member) {
        final canvas = TestRecordingCanvas();
        renderTerminal(tester)
            .paint(TestRecordingPaintingContext(canvas), Offset.zero);
        return canvas.invocations
            .where((call) => call.invocation.memberName == member)
            .length;
      }

      await show(tester, terminal, texture: false);
      expect(count(#drawPicture), greaterThanOrEqualTo(12));
      expect(count(#drawRawAtlas), 0);

      await show(tester, terminal, texture: true);
      await settle(tester);
      expect(count(#drawPicture), 0);
      expect(count(#drawRawAtlas), 1);
    });

    testWidgets('never shows an old glyph after a change', (tester) async {
      final terminal = terminalWith(_mixedText);
      Future<void> check(
        String what, {
        double pixelRatio = 2.625,
        double fontSize = 14,
        double textScale = 1,
        TerminalTheme theme = _whiteText,
        int tolerance = _rounding,
        Offset at = Offset.zero,
      }) async {
        // The first frame after the change, and the screen once it settles.
        final frames = <Uint8List>[];
        for (final texture in [false, true]) {
          await show(tester, terminal, texture: texture);
          if (texture) {
            await settle(tester);
            expect(textureOf(tester).rowsDrawn, greaterThan(5), reason: what);
          }
          for (final count in [1, 3]) {
            await show(
              tester,
              terminal,
              texture: texture,
              pixelRatio: pixelRatio,
              fontSize: fontSize,
              textScale: textScale,
              theme: theme,
              at: at,
              frames: count,
            );
            if (texture && count > 1) await settle(tester);
            frames.add(await pixels(tester));
          }
        }
        expect(textureOf(tester).rowsDrawn, greaterThan(5), reason: what);
        expectSame(frames[2], frames[0], '$what, first frame');
        expectSame(
          frames[3],
          frames[1],
          '$what, settled',
          tolerance: tolerance,
        );
      }

      await check('a larger font', fontSize: 17);
      await check('a text scale', textScale: 1.3);
      await check(
        'another theme',
        theme: monkey_themes.TerminalThemes.monkeyLight.toXtermTheme(),
        tolerance: 128,
      );
      await check('another pixel ratio', pixelRatio: 2);
      await check('another place', at: const Offset(3.3, 7.7));
    });

    testWidgets('holds nothing off the screen, and starts anew after it', (
      tester,
    ) async {
      void enter(AppLifecycleState state) =>
          tester.binding.handleAppLifecycleStateChanged(state);
      addTearDown(() => enter(AppLifecycleState.resumed));
      final terminal = terminalWith(_mixedText);
      await show(tester, terminal, texture: false);
      final expected = await pixels(tester);
      await show(tester, terminal, texture: true);
      await settle(tester);
      expect(textureOf(tester).bytes, greaterThan(0));

      enter(AppLifecycleState.inactive);
      expect(textureOf(tester).bytes, greaterThan(0), reason: 'still visible');
      enter(AppLifecycleState.hidden);
      enter(AppLifecycleState.paused);
      expect(textureOf(tester).bytes, 0);

      enter(AppLifecycleState.hidden);
      enter(AppLifecycleState.inactive);
      enter(AppLifecycleState.resumed);
      await tester.pump();
      expectSame(await pixels(tester), expected, 'first frame after a pause');
      await settle(tester);
      expect(textureOf(tester).rowsDrawn, greaterThan(5));
      expectSame(await pixels(tester), expected, 'some time after a pause');

      tester.binding.handleMemoryPressure();
      expect(textureOf(tester).bytes, 0);
      await tester.pump();
      expect(textureOf(tester).isBusy, isFalse, reason: 'takes none for now');
      expectSame(await pixels(tester), expected, 'after memory pressure');
    });

    group('when drawing glyphs', () {
      late _GlyphSource source;
      late TerminalGlyphTexture texture;
      late BufferLine line;
      var changes = 0;

      setUp(() {
        source = _GlyphSource();
        changes = 0;
        texture = TerminalGlyphTexture(source, 1, () => changes++);
        line = terminalWith('text').buffer.lines[0];
      });
      tearDown(() => texture.dispose());

      /// Whether the row came from the texture; if not, the painter draws it.
      bool drawRow() {
        final calls = _draw(texture, source, [line]);
        expect(calls, hasLength(texture.rowsDrawn));
        return texture.rowsDrawn == 1;
      }

      Future<void> startDrawing(WidgetTester tester) =>
          tester.pump(const Duration(milliseconds: 60));
      // The engine works in real time, and the code that waits for it only runs
      // on in a pump.
      Future<void> finishDrawing(WidgetTester tester) async {
        for (var i = 0; texture.isDrawing; i++) {
          expect(i, lessThan(2000), reason: 'the glyphs are never drawn');
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }

      testWidgets('fails, leaves the rows to the painter', (tester) async {
        source.fails = true;
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(source.glyphs, 1);
        expect(drawRow(), isFalse);
        expect(texture.bytes, 0);
        // It does not try over and over.
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(source.glyphs, 1);

        // It tries again once the app is back on the screen.
        source.fails = false;
        texture
          ..didChangeAppLifecycleState(AppLifecycleState.resumed)
          ..reset();
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(drawRow(), isTrue);
      });

      testWidgets('draws nothing, leaves the rows to the painter', (
        tester,
      ) async {
        source.isBlank = true;
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(drawRow(), isFalse);
        expect(texture.bytes, 0);
      });

      testWidgets('is overtaken by a reset, drops what it drew', (
        tester,
      ) async {
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        texture.reset();
        await finishDrawing(tester);
        expect(changes, 0);
        expect(texture.bytes, 0);
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(changes, 1);
        expect(drawRow(), isTrue);
      });

      testWidgets('draws none for a row that the painter draws anyway', (
        tester,
      ) async {
        final lines = terminalWith('text█\r\ntext').buffer.lines;
        line = lines[0];
        expect(drawRow(), isFalse);
        expect(texture.isBusy, isFalse);
        line = lines[1];
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(drawRow(), isTrue);
        line = lines[0];
        expect(drawRow(), isFalse);
      });

      testWidgets('draws large ones a few at a time', (tester) async {
        source.cellSize = const Size(100, 200);
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        // "t", "e" and "x" at four quarters of a pixel. 24 fit.
        expect(source.glyphs, 12);

        line = terminalWith('bcdfghijklmnop').buffer.lines[0];
        expect(drawRow(), isFalse);
        source.glyphs = 0;
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(source.glyphs, 24);

        // One that is larger than the largest drawing.
        source
          ..cellSize = const Size(1100, 2200)
          ..glyphs = 0;
        texture.reset();
        expect(drawRow(), isFalse);
        await startDrawing(tester);
        await finishDrawing(tester);
        expect(source.glyphs, 0);
        expect(texture.isBusy, isFalse);
        expect(drawRow(), isFalse);
      });
    });

    group('with more than one page', () {
      late _GlyphSource source;
      late TerminalGlyphTexture texture;

      setUp(() {
        // 81 glyphs fit on a page. They are wider than their cells.
        source = _GlyphSource()
          ..cellSize = const Size(100, 200)
          ..fontSize = 110;
        texture = TerminalGlyphTexture(source, 1, () {});
      });
      tearDown(() => texture.dispose());

      // Glyphs wider than their cells, and glyphs that end within the pixel that
      // the next cell begins in.
      for (final (width, fontSize) in [(100.0, 110.0), (100.25, 100.25)]) {
        testWidgets(
          'draws overlapping glyphs in the order of the painter ($width)',
          (tester) async {
            source
              ..cellSize = Size(width, 200)
              ..fontSize = fontSize;
            final lines = terminalWith('ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^\r\n^A')
                .buffer
                .lines;
            await _drawUntilDone(tester, texture, source, [lines[0]]);
            expect(texture.pages, 2);
            final places = _draw(texture, source, [lines[1]]);
            expect(texture.rowsDrawn, 1);
            expect(places, [
              [0.0],
              [100.0],
            ]);
          },
        );
      }

      testWidgets('keeps a full texture for a while', (tester) async {
        final all = String.fromCharCodes([for (var i = 33; i < 111; i++) i]);
        final lines = terminalWith('$all\r\n\x1b[1m$all\x1b[0m\r\n')
            .buffer
            .lines;
        final both = [lines[0], lines[1]];
        for (var i = 0; i < 700; i++) {
          _draw(texture, source, const []);
        }
        await _drawUntilDone(tester, texture, source, both);
        expect(texture.pages, TerminalGlyphTexture.maxPages);
        expect(texture.rowsLeft, greaterThan(0));

        final glyphs = source.glyphs;
        for (var i = 0; i < 500; i++) {
          _draw(texture, source, both);
        }
        expect(texture.pages, TerminalGlyphTexture.maxPages);
        expect(source.glyphs, glyphs);
        for (var i = 0; i < 101; i++) {
          _draw(texture, source, both);
        }
        expect(texture.pages, 0);
        expect(texture.isBusy, isTrue);
        texture.reset();
      });
    });

    testWidgets('settings offer it only where it is supported', (tester) async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      Future<void> showSettings({required bool? supported}) =>
          tester.pumpWidget(
            ProviderScope(
              key: ValueKey(supported),
              overrides: [
                databaseProvider.overrideWithValue(database),
                if (supported != null)
                  terminalGlyphTextureSupportedProvider.overrideWithValue(
                    supported,
                  ),
              ],
              child: const MaterialApp(
                home: Material(child: DiagnosticsSettingsBody()),
              ),
            ),
          );
      final tile = find.byKey(
        const ValueKey('settings-terminal-glyph-texture'),
      );

      await showSettings(supported: null);
      expect(tile, findsNothing);
      await showSettings(supported: true);
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(tester.element(tile));
      expect(container.read(terminalGlyphTextureNotifierProvider), isFalse);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(container.read(terminalGlyphTextureNotifierProvider), isTrue);
    });

    testWidgets('leaves what does not fit to the painter', (tester) async {
      final terminal = Terminal();
      final expected = <Uint8List>[];
      var left = 0;
      for (final texture in [false, true]) {
        await show(tester, terminal, texture: texture, fontSize: 22);
        final columns = terminal.viewWidth ~/ 2;
        final rows = terminal.viewHeight;
        for (var screen = 0; screen * columns * rows < 6000; screen++) {
          final first = 0x4E00 + screen * columns * rows;
          terminal.write(
            '\x1b[H${[
              for (var row = 0; row < rows; row++) String.fromCharCodes([for (var i = 0; i < columns; i++) first + row * columns + i]),
            ].join('\r\n')}',
          );
          await tester.pump();
          if (texture) {
            await settle(tester);
            final state = textureOf(tester);
            expect(state.pages, lessThanOrEqualTo(4));
            expect(state.bytes, lessThanOrEqualTo(16 << 20));
            left = math.max(left, state.rowsLeft);
          }
          // Each takes 3.5 MB.
          if (screen % 4 != 0) continue;
          final actual = await pixels(tester);
          if (texture) {
            expectSame(actual, expected[screen ~/ 4], 'screen $screen');
          } else {
            expected.add(actual);
          }
        }
      }
      expect(textureOf(tester).pages, TerminalGlyphTexture.maxPages);
      expect(left, greaterThan(0));
    });
  });
}

/// The places across the screen that [lines] are drawn at from the
/// texture, call by call.
List<List<double>> _draw(
  TerminalGlyphTexture texture,
  _GlyphSource source,
  List<BufferLine> lines,
) {
  final canvas = TestRecordingCanvas();
  texture.beginFrame(canvas, Offset.zero, Offset.zero, 1);
  for (final (i, line) in lines.indexed) {
    texture.addLine(line, Offset(0, source.cellSize.height * i));
  }
  texture.flush();
  return [
    for (final RecordedInvocation(:invocation) in canvas.invocations)
      if (invocation.memberName == #drawRawAtlas)
        [
          for (final (i, value)
              in (invocation.positionalArguments[1] as Float32List).indexed)
            if (i % 4 == 2) value,
        ],
  ];
}

/// Draws [lines] over and over until every glyph that fits is in the texture.
Future<void> _drawUntilDone(
  WidgetTester tester,
  TerminalGlyphTexture texture,
  _GlyphSource source,
  List<BufferLine> lines,
) async {
  _draw(texture, source, lines);
  for (var i = 0; texture.isBusy; i++) {
    expect(i, lessThan(400), reason: 'the texture is never done');
    await tester.pump(const Duration(milliseconds: 60));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
    _draw(texture, source, lines);
  }
}

/// A painter whose glyphs can go wrong.
class _GlyphSource implements TerminalGlyphSource {
  bool fails = false;
  bool isBlank = false;
  int glyphs = 0;

  @override
  Size cellSize = const Size(10, 20);
  double fontSize = 10;

  @override
  Color resolveMonkeyTerminalCellForegroundColor(CellData cellData) =>
      const Color(0xFFFFFFFF);

  @override
  bool isRectPaintedBlockElement(int charCode) => charCode == 0x2588;

  @override
  ui.Paragraph layOutGlyph(
    int charCode, {
    required bool bold,
    required bool italic,
  }) {
    glyphs++;
    if (fails) {
      throw StateError('no graphics memory');
    }
    final builder = ui.ParagraphBuilder(
      ui.ParagraphStyle(fontSize: fontSize, height: 1.5),
    )..addText(isBlank ? ' ' : String.fromCharCode(charCode));
    return builder.build()
      ..layout(const ui.ParagraphConstraints(width: double.infinity));
  }
}
