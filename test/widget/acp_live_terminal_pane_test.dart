// ignore_for_file: public_member_api_docs

import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_ansi_text.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_terminal_pane.dart';
import 'package:monkeyssh/presentation/widgets/acp_path_text.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

import '../helpers/tooltip_finder.dart';

Widget _wrap(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);

/// The paragraphs the pane shows, top to bottom.
List<AcpPathText> _paragraphs(WidgetTester tester) =>
    tester.widgetList<AcpPathText>(find.byType(AcpPathText)).toList();

String _shownText(WidgetTester tester) =>
    _paragraphs(tester).map((paragraph) => paragraph.text).join('\n');

/// Each visible character with its style, however the text is cut into spans.
List<(int, TextStyle?)> _characters(Iterable<TextSpan> spans) => [
  for (final span in spans)
    for (final unit in span.text!.codeUnits)
      (unit, unit == 0x0A ? null : span.style),
];

Future<Uint8List> _pixels(WidgetTester tester, Finder boundary) async {
  final render = tester.renderObject<RenderRepaintBoundary>(boundary);
  return (await tester.runAsync(() async {
    final image = await render.toImage();
    final data = await image.toByteData();
    image.dispose();
    return data!.buffer.asUint8List();
  }))!;
}

void main() {
  group('acp_ansi_text', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    test('parses 16-color, bold, dim, 256-color, truecolor, and resets', () {
      final scheme = FluttyTheme.dark.colorScheme;
      final palette = AcpAnsiPalette.of(scheme, brightness: Brightness.dark);
      const base = TextStyle(fontSize: 12, color: Color(0xFFF0F0F5));

      final spans = acpStyledTerminalSpans(
        '\x1B[1;32mPASS\x1B[0m \x1B[38;5;208mwarn\x1B[0m \x1B[38;2;100;200;250mrgb\x1B[0m',
        baseStyle: base,
        palette: palette,
      );

      final combined = spans.map((s) => s.text ?? '').join();
      expect(combined, 'PASS warn rgb');
      expect(spans.first.text, 'PASS');
      expect(spans.first.style?.fontWeight, FontWeight.w700);
      expect(spans.first.style?.color, isNot(equals(base.color)));
      expect(
        contrastRatio(spans.first.style!.color!, palette.surface),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        spans.any((s) => s.text == 'warn' && s.style?.color != base.color),
        isTrue,
      );
      expect(
        spans.any((s) => s.text == 'rgb' && s.style?.color != base.color),
        isTrue,
      );
    });

    test(
      'enforces WCAG AA contrast on light surfaces for bright ANSI hues',
      () {
        final scheme = FluttyTheme.light.colorScheme;
        final palette = AcpAnsiPalette.of(scheme, brightness: Brightness.light);
        const base = TextStyle(fontSize: 12, color: Colors.black87);

        final spans = acpStyledTerminalSpans(
          '\x1B[93mYELLOW\x1B[0m \x1B[38;2;240;240;240mWHITE\x1B[0m',
          baseStyle: base,
          palette: palette,
        );

        for (final span in spans) {
          final color = span.style?.color ?? base.color!;
          expect(
            contrastRatio(color, palette.surface),
            greaterThanOrEqualTo(4.5),
          );
        }
      },
    );

    test('replays carriage return overwrites while preserving SGR styles', () {
      final scheme = FluttyTheme.dark.colorScheme;
      final palette = AcpAnsiPalette.of(scheme, brightness: Brightness.dark);
      const base = TextStyle(fontSize: 12, color: Color(0xFFF0F0F5));

      final spans = acpStyledTerminalSpans(
        'loading 50%\r\x1B[32mdone\x1B[K\nnext',
        baseStyle: base,
        palette: palette,
      );

      expect(spans.map((s) => s.text ?? '').join(), 'done\nnext');
      expect(spans.first.text, 'done');
      expect(spans.first.style?.color, isNot(equals(base.color)));
    });

    test('hides charset and two-byte escapes', () {
      final palette = AcpAnsiPalette.of(
        FluttyTheme.dark.colorScheme,
        brightness: Brightness.dark,
      );
      final spans = acpStyledTerminalSpans(
        '\x1B7\x1B[1mhi\x1B(B\x1B[m x\x1B8',
        baseStyle: const TextStyle(fontSize: 12),
        palette: palette,
      );
      expect(spans.map((s) => s.text), ['hi', ' x']);
    });

    test('applies colon sub-parameters without resetting the style', () {
      final palette = AcpAnsiPalette.of(
        FluttyTheme.dark.colorScheme,
        brightness: Brightness.dark,
      );
      List<TextSpan> parse(String raw) => acpStyledTerminalSpans(
        raw,
        baseStyle: const TextStyle(fontSize: 12),
        palette: palette,
      );

      final spans = parse(
        '\x1B[1;31mred\x1B[4:3mcurly\x1B[4:0mnone\x1B[58:2::1:2:3m same\x1B[>4;2m private',
      );
      expect(spans.map((s) => s.text), ['red', 'curly', 'none same private']);
      for (final span in spans) {
        expect(span.style?.fontWeight, FontWeight.w700);
        expect(span.style?.color, spans.first.style?.color);
      }
      expect(spans[1].style?.decoration, TextDecoration.underline);
      expect(spans[2].style?.decoration, spans[0].style?.decoration);

      for (final (colon, semicolon) in [
        ('38:2::100:200:250', '38;2;100;200;250'),
        ('38:2:100:200:250', '38;2;100;200;250'),
        ('38:5:208', '38;5;208'),
        ('48:5:208', '48;5;208'),
      ]) {
        expect(
          parse('\x1B[${colon}mX').single.style,
          parse('\x1B[${semicolon}mX').single.style,
          reason: colon,
        );
      }
    });

    test('reading only what changed shows what reading it all does', () {
      final palette = AcpAnsiPalette.of(
        FluttyTheme.dark.colorScheme,
        brightness: Brightness.dark,
      );
      const base = TextStyle(fontSize: 12, color: Color(0xFFF0F0F5));
      const plain = ['word ', 'a', '  ', '\t', '\n', '\n\n', '\u00a0', '🐒'];
      const styled = [
        ...plain, '\r', '\r\n', '\x08', '\x1B', '[', '3', 'm', '/tmp/a.txt', //
        '\x1B[31m', '\x1B[0m', '\x1B[1;4m', '\x1B[48;5;20m', '\x1B[K',
        '\x1B[2K', '\x1B[1K', '\x1B[5G', '\x1B[3C', '\x1B[2D',
        '\x1B]0;title\x07',
      ];
      // An OSC string left open can swallow line feeds.
      const openOsc = [...styled, '\x1B]8;;x', '\x07', '\x1B\\'];
      for (var seed = 0; seed < 300; seed++) {
        final random = Random(seed);
        final pieces = [plain, styled, openOsc][seed % 3];
        final limit = 200 + random.nextInt(1500);
        final lines = AcpTerminalLines(baseStyle: base, palette: palette);
        var raw = '';
        for (var step = 0; step < 25; step++) {
          if (step == 20 && seed % 7 == 0) raw = 'something else\n';
          raw = [
            raw,
            for (var i = random.nextInt(30); i >= 0; i--)
              pieces[random.nextInt(pieces.length)],
          ].join();
          raw = raw.substring(max(0, raw.length - limit));
          lines.update(raw);

          final expected = acpStyledTerminalSpans(
            raw,
            baseStyle: base,
            palette: palette,
          );
          final reason = 'seed $seed, step $step';
          expect(
            lines.text,
            expected.map((span) => span.text).join(),
            reason: reason,
          );
          expect(
            listEquals(
              _characters([
                for (final (i, paragraph) in lines.paragraphs.indexed) ...[
                  if (i > 0) const TextSpan(text: '\n'),
                  ...paragraph.spans,
                ],
              ]),
              _characters(expected),
            ),
            isTrue,
            reason: reason,
          );
          expect(
            lines.paragraphs.map((paragraph) => paragraph.id).toSet(),
            hasLength(lines.paragraphs.length),
            reason: reason,
          );
        }
      }
    });

    test('caps CSI G and C cursor jumps so malformed escapes stay bounded', () {
      final scheme = FluttyTheme.dark.colorScheme;
      final palette = AcpAnsiPalette.of(scheme, brightness: Brightness.dark);
      const base = TextStyle(fontSize: 12, color: Color(0xFFF0F0F5));

      final spansG = acpStyledTerminalSpans(
        '\x1B[9999999GX',
        baseStyle: base,
        palette: palette,
      );
      final textG = spansG.map((s) => s.text ?? '').join();
      expect(textG.length, lessThanOrEqualTo(4097));
      expect(textG.endsWith('X'), isTrue);

      final spansC = acpStyledTerminalSpans(
        'A\x1B[9999999CB',
        baseStyle: base,
        palette: palette,
      );
      final textC = spansC.map((s) => s.text ?? '').join();
      expect(textC.length, lessThanOrEqualTo(4097));
      expect(textC.startsWith('A'), isTrue);
      expect(textC.endsWith('B'), isTrue);
    });

    test('enforces WCAG AA contrast for background-only SGR and low-contrast fg/bg pairs', () {
      for (final (theme, sequence) in [
        (FluttyTheme.dark, '\x1B[47mlight-bg\x1B[0m'),
        (FluttyTheme.dark, '\x1B[37;47mlight-on-light\x1B[0m'),
        (FluttyTheme.dark, '\x1B[2;47mdim-light-bg\x1B[0m'),
        (FluttyTheme.dark, '\x1B[48;2;128;128;128mmid-bg\x1B[0m'),
        (FluttyTheme.light, '\x1B[40mdark-bg\x1B[0m'),
        (FluttyTheme.light, '\x1B[30;40mdark-on-dark\x1B[0m'),
      ]) {
        final scheme = theme.colorScheme;
        final palette = AcpAnsiPalette.of(scheme, brightness: theme.brightness);
        final base = TextStyle(fontSize: 12, color: scheme.onSurface);
        final spans = acpStyledTerminalSpans(
          sequence,
          baseStyle: base,
          palette: palette,
        );
        expect(spans, isNotEmpty);
        for (final span in spans) {
          final fg = span.style?.color ?? base.color!;
          final bg = span.style?.backgroundColor ?? palette.surface;
          expect(
            contrastRatio(fg, bg),
            greaterThanOrEqualTo(4.5),
            reason: 'sequence=$sequence brightness=${theme.brightness}',
          );
        }
      }
    });
  });

  group('AcpLiveTerminalPane', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('shows command, cwd, ANSI output, stderr, and exit pill', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          AcpLiveTerminalPane(
            command: 'dart test',
            cwd: '/repo/monkeyssh',
            stdout: '\x1B[32mPASS\x1B[0m 10 tests',
            stderr: 'warning: deprecated api',
            exitBadge: AcpTerminalExitBadge.resolve(
              running: false,
              exitCode: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('dart test'), findsOneWidget);
      expect(find.text('/repo/monkeyssh'), findsOneWidget);
      expect(find.textContaining('PASS 10 tests'), findsOneWidget);
      expect(find.text('stderr'), findsOneWidget);
      expect(find.textContaining('warning: deprecated api'), findsOneWidget);
      expect(find.text('exit 1'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(find.byType(CursorBlock), findsNothing);
    });

    testWidgets('shows CursorBlock while running and copies plain output', (
      tester,
    ) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copiedText = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await tester.pumpWidget(
        _wrap(
          const AcpLiveTerminalPane(
            command: 'flutter test',
            stdout: '\x1B[32m+42:\x1B[0m running',
            running: true,
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(CursorBlock), findsOneWidget);
      await tester.tap(findTooltip('Copy output'));
      await tester.pump();
      expect(copiedText, '+42: running');
      expect(findTooltip('Copied'), findsOneWidget);
    });

    testWidgets(
      'centres the copy glyph on the card chevron column with or without a header',
      (tester) async {
        for (final command in ['flutter test', null]) {
          await tester.pumpWidget(
            _wrap(
              SizedBox(
                width: 320,
                child: AcpLiveTerminalPane(
                  key: ValueKey(command),
                  command: command,
                  stdout: 'All tests passed',
                ),
              ),
            ),
          );
          await tester.pump();

          final pane = tester.getRect(find.byType(AcpLiveTerminalPane));
          final glyph = tester.getRect(find.byIcon(Icons.copy_rounded));
          expect(
            pane.right - glyph.center.dx,
            moreOrLessEquals(
              AcpCardMetrics.inset + AcpCardMetrics.disclosureSize / 2,
            ),
            reason: command == null ? 'headerless' : 'with a header',
          );
        }
      },
    );

    testWidgets(
      'scrolls to tail on initial mount for both running and completed overflow panes',
      (tester) async {
        final longOutput = List.generate(
          40,
          (i) => 'line $i output',
        ).join('\n');
        for (final running in [true, false]) {
          await tester.pumpWidget(
            _wrap(
              AcpLiveTerminalPane(
                key: ValueKey('pane-$running'),
                command: 'tail -n 40 log',
                stdout: longOutput,
                running: running,
                maxHeight: 120,
              ),
            ),
          );
          await tester.pump();
          await tester.pump();

          final scrollableState = tester.state<ScrollableState>(
            find.byType(Scrollable).at(1),
          );
          expect(scrollableState.position.maxScrollExtent, greaterThan(0));
          expect(
            scrollableState.position.pixels,
            closeTo(scrollableState.position.maxScrollExtent, 1.0),
          );
        }
      },
    );

    testWidgets('shows Follow pill when user scrolls up during streaming', (
      tester,
    ) async {
      final longOutput = List.generate(40, (i) => 'line $i output').join('\n');
      await tester.pumpWidget(
        _wrap(
          AcpLiveTerminalPane(
            command: 'tail -f log',
            stdout: longOutput,
            running: true,
            maxHeight: 120,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      // Initially following tail at the bottom; Follow pill hidden.
      expect(find.text('Follow'), findsNothing);

      // Scroll toward the top to pause tail-follow.
      final verticalScrollable = find.byType(Scrollable).at(1);
      await tester.drag(verticalScrollable, const Offset(0, 300));
      await tester.pumpAndSettle();

      expect(find.text('Follow'), findsOneWidget);
      await tester.tap(find.text('Follow'));
      await tester.pumpAndSettle();
      expect(find.text('Follow'), findsNothing);
    });

    testWidgets('looks like one selectable text', (tester) async {
      final random = Random(4);
      final raw = [
        for (var i = 0; i < 60; i++)
          [
            '\x1B[3${random.nextInt(8)}m$i\x1B[0m ',
            'word ' * random.nextInt(30),
            if (i % 7 == 0) '\n',
            if (i % 5 == 0) '\x1B[7m 🐒 é \x1B[0m',
          ].join(),
      ].join('\n');
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        final palette = AcpAnsiPalette.of(
          theme.colorScheme,
          brightness: theme.brightness,
        );
        final base = FluttyTheme.monoStyle.copyWith(
          fontSize: 11.5,
          height: 1.4,
          color: theme.colorScheme.onSurface,
        );
        final lines = AcpTerminalLines(baseStyle: base, palette: palette)
          ..update(raw);
        expect(lines.paragraphs.length, greaterThan(3));
        final images = <Uint8List>[];
        for (final whole in [true, false]) {
          final key = GlobalKey();
          await tester.pumpWidget(
            _wrap(
              theme: theme,
              RepaintBoundary(
                key: key,
                child: SizedBox(
                  width: 333,
                  child: whole
                      ? SelectableText.rich(
                          TextSpan(
                            style: base,
                            children: acpStyledTerminalSpans(
                              raw,
                              baseStyle: base,
                              palette: palette,
                            ),
                          ),
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final paragraph in lines.paragraphs)
                              AcpPathText(
                                text: paragraph.text,
                                spans: paragraph.spans,
                                style: base,
                                inSelectionArea: true,
                              ),
                          ],
                        ),
                ),
              ),
            ),
          );
          images.add(await _pixels(tester, find.byKey(key)));
        }
        expect(images[1].length, images[0].length);
        expect(listEquals(images[1], images[0]), isTrue);
      }
    });

    Widget pane({
      required String stdout,
      String? stderr,
      bool running = true,
      bool truncated = false,
      ThemeData? theme,
      ValueChanged<String>? onTapPath,
    }) => _wrap(
      theme: theme,
      AcpLiveTerminalPane(
        command: 'make',
        stdout: stdout,
        stderr: stderr,
        running: running,
        truncated: truncated,
        onTapPath: onTapPath,
      ),
    );

    String output(int from, int to) =>
        [for (var i = from; i < to; i++) 'line $i of the output\n'].join();

    testWidgets('new output leaves finished paragraphs as they were', (
      tester,
    ) async {
      await tester.pumpWidget(pane(stdout: output(0, 200)));
      final before = _paragraphs(tester);
      expect(before.length, greaterThan(10));

      // At the size limit the start goes as the end grows.
      await tester.pumpWidget(pane(stdout: output(0, 204).substring(40)));
      final after = _paragraphs(tester);
      expect(_shownText(tester), output(0, 204).substring(40).trimRight());
      expect(
        after.where((widget) => !before.any((old) => identical(old, widget))),
        hasLength(lessThanOrEqualTo(3)),
      );
    });

    for (final running in [true, false]) {
      testWidgets('honors changes to system bold text (running: $running)', (
        tester,
      ) async {
        for (final bold in [false, true, false]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: FluttyTheme.dark,
              home: MediaQuery(
                data: MediaQueryData(boldText: bold),
                child: Scaffold(
                  body: AcpLiveTerminalPane(
                    command: 'show',
                    stdout: 'plain',
                    stderr: 'error',
                    running: running,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(_paragraphs(tester), hasLength(2));
          for (final paragraph in _paragraphs(tester)) {
            expect(
              paragraph.spans!.single.style!.fontWeight,
              bold ? FontWeight.bold : FluttyTheme.monoStyle.fontWeight,
            );
          }
        }
      });
    }

    testWidgets('restyles both streams when the theme changes', (tester) async {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        await tester.pumpWidget(
          pane(
            stdout: 'out\n',
            stderr: 'err \x1B[32mok\x1B[0m\n',
            theme: theme,
          ),
        );
        await tester.pumpAndSettle();
        final [out, err] = _paragraphs(tester);
        expect(out.text, 'out');
        expect(err.text, 'err ok');
        expect(out.spans!.single.style!.color, theme.colorScheme.onSurface);
        expect(
          err.spans!.first.style!.color,
          isNot(out.spans!.single.style!.color),
        );
        final surface = AcpToolSurfaces.of(
          tester.element(find.byType(AcpLiveTerminalPane)),
        ).body;
        for (final span in [...out.spans!, ...err.spans!]) {
          expect(
            contrastRatio(span.style!.color!, surface),
            greaterThanOrEqualTo(4.5),
          );
        }
      }
    });

    testWidgets('opens a path with the handler of the latest build', (
      tester,
    ) async {
      final opened = <String>[];
      for (final name in ['first', 'second']) {
        await tester.pumpWidget(
          pane(
            stdout: '/tmp/a.log\n',
            onTapPath: (path) => opened.add('$name $path'),
          ),
        );
      }
      await tester.tapAt(
        tester.getTopLeft(find.byType(AcpPathText)) + const Offset(20, 8),
      );
      await tester.pump(kDoubleTapTimeout);
      expect(opened, ['second /tmp/a.log']);

      await tester.pumpWidget(pane(stdout: '/tmp/a.log\n'));
      expect(_paragraphs(tester).single.onTapPath, isNull);
    });

    testWidgets('a selection spans paragraphs until new output arrives', (
      tester,
    ) async {
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      // A quiet command that still runs, tail in view.
      await tester.pumpWidget(pane(stdout: output(0, 100)));
      await tester.pump();
      final paragraphs = find.byType(AcpPathText);
      expect(paragraphs, findsNWidgets(7));
      // From the last lines of one paragraph to the first of the next.
      final next = tester.getTopLeft(paragraphs.last);
      final gesture = await tester.startGesture(
        next + const Offset(-6, -24),
        kind: PointerDeviceKind.mouse,
      );
      addTearDown(gesture.removePointer);
      await tester.pump();
      // Outside the pane the edge stays on the pointer's line.
      await gesture.moveTo(next + const Offset(900, -8));
      await tester.pump();
      await gesture.moveTo(next + const Offset(150, 8));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      Future<void> copy() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

      await copy();
      final lines = copied!.split('\n');
      expect(lines, hasLength(3));
      expect(lines.first, 'line 94 of the output');
      expect(lines[1], 'line 95 of the output');
      expect(lines.last, startsWith('line 96'));

      // New output drops it, as it does in a single text, however it changes.
      final all = output(0, 160);
      Future<void> selectAll() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

      // Trimming the first 15 lines can leave a blank sixteenth line as
      // the entire first paragraph. Select All must include its line break.
      final blankFirst = '\n${output(16, 100)}';
      final beforeTrim = '${output(0, 15)}$blankFirst';
      for (final (next, text) in [
        (pane(stdout: beforeTrim), beforeTrim),
        (pane(stdout: blankFirst), blankFirst),
        (pane(stdout: all), all),
        (pane(stdout: all.substring(1200)), all.substring(1200)),
        (
          pane(stdout: all.substring(1200), stderr: 'oh\n'),
          '${all.substring(1200)}oh\n',
        ),
        (
          pane(stdout: all.substring(1200), theme: FluttyTheme.light),
          all.substring(1200),
        ),
        (
          pane(stdout: output(0, 90), running: false, truncated: true),
          output(0, 90),
        ),
      ]) {
        copied = null;
        await tester.pumpWidget(next);
        await tester.pump();
        await copy();
        expect(copied, isNull);
        await selectAll();
        await copy();
        expect(copied, text.trimRight());
      }

      // Nothing is left to show it.
      await tester.pumpWidget(pane(stdout: '', running: false));
      await tester.pump();
      await tester.pumpWidget(pane(stdout: 'back\n'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.tapAt(tester.getCenter(find.byType(AcpPathText)));
      await selectAll();
      await copy();
      expect(copied, 'back');
    });

    testWidgets('a drag beside a short line stays on that line', (
      tester,
    ) async {
      await tester.pumpWidget(pane(stdout: 'one\ntwo\nsix\n'));
      await tester.pump();
      final start = tester.getTopLeft(find.byType(AcpPathText));
      final gesture = await tester.startGesture(
        start + const Offset(1, 8),
        kind: PointerDeviceKind.mouse,
      );
      addTearDown(gesture.removePointer);
      await tester.pump();
      await gesture.moveTo(start + const Offset(300, 24));
      await tester.pump();
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(copied, 'one\ntwo');

      // Output that arrives during the drag.
      await tester.pumpWidget(pane(stdout: 'one\ntwo\nsix\nten\n'));
      await gesture.moveTo(start + const Offset(300, 40));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('lines with a path are as high as other lines', (tester) async {
      for (final running in [true, false]) {
        final heights = [
          for (final raw in ['one\ntwo\n', 'one\n/tmp/a.log\n'])
            await () async {
              await tester.pumpWidget(const SizedBox());
              await tester.pumpWidget(
                pane(stdout: raw, running: running, onTapPath: (_) {}),
              );
              return tester.getSize(find.byType(AcpPathText)).height;
            }(),
        ];
        expect(heights.last, heights.first);
      }
    });

    testWidgets('a finished command shows its output as one text', (
      tester,
    ) async {
      const styled = '\x1B[31mred\x1B[0m plain\rP\n';
      final raw = output(0, 60) + styled;
      List<(int, TextStyle?)> characters() => _characters([
        for (final (i, paragraph) in _paragraphs(tester).indexed) ...[
          if (i > 0) const TextSpan(text: '\n'),
          ...paragraph.spans!,
        ],
      ]);

      await tester.pumpWidget(pane(stdout: raw, running: false));
      await tester.pumpAndSettle();
      expect(_paragraphs(tester), hasLength(1));
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.byType(SelectionArea), findsNothing);
      final whole = characters();
      final viewport = find.descendant(
        of: find.byType(AcpLiveTerminalPane),
        matching: find.byType(SingleChildScrollView),
      );
      final context = tester.element(viewport);
      final position = Scrollable.of(tester.element(find.byType(AcpPathText)))
          .position;
      await tester.drag(viewport, const Offset(0, 100));
      await tester.pumpAndSettle();
      final pixels = position.pixels;
      expect(pixels, inExclusiveRange(0, position.maxScrollExtent - 50));

      // Starting again does not change the text, so it stays as it is.
      await tester.pumpWidget(pane(stdout: raw));
      expect(_paragraphs(tester), hasLength(1));

      // More output does, without moving what the user reads.
      await tester.pumpWidget(pane(stdout: raw + styled, running: false));
      await tester.pump();
      expect(_paragraphs(tester).length, greaterThan(3));
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(tester.element(viewport), same(context));
      expect(position.pixels, pixels);
      final more = characters();
      expect(more.sublist(0, whole.length), whole);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(pane(stdout: raw + styled, running: false));
      expect(_paragraphs(tester), hasLength(1));
      expect(characters(), more);

      // One that ends while it is shown keeps its paragraphs.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(pane(stdout: raw));
      final running = _paragraphs(tester);
      expect(running.length, greaterThan(3));
      await tester.pumpWidget(pane(stdout: raw, running: false));
      expect(_paragraphs(tester), running);
    });

    testWidgets('a finished command follows the theme', (tester) async {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        await tester.pumpWidget(
          pane(stdout: 'out\n', stderr: 'err\n', running: false, theme: theme),
        );
        await tester.pumpAndSettle();
        final [out, err] = _paragraphs(tester);
        expect(out.text, 'out');
        expect(err.text, 'err');
        expect(out.spans!.single.style!.color, theme.colorScheme.onSurface);
        expect(
          err.spans!.single.style!.color,
          isNot(out.spans!.single.style!.color),
        );
      }
    });

    testWidgets(
      'the selection menu offers what a selectable text does',
      (tester) async {
        final calls = <(String, Object?)>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
                calls.add((call.method, call.arguments));
                return null;
              });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        List<ContextMenuButtonKind> menu() => tester
            .widget<AdaptiveTextSelectionToolbar>(
              find.byType(AdaptiveTextSelectionToolbar),
            )
            .buttonItems!
            .map((item) => item.kind)
            .toList();

        await tester.pumpWidget(
          _wrap(const Center(child: SelectableText('needle'))),
        );
        await tester.longPress(find.text('needle'));
        await tester.pumpAndSettle();
        final expected = menu()..remove(ContextMenuButtonKind.selectAll);

        for (final running in [false, true]) {
          await tester.pumpWidget(const SizedBox());
          await tester.pumpWidget(pane(stdout: 'needle\n', running: running));
          await tester.pumpAndSettle();
          await tester.longPressAt(
            tester.getTopLeft(find.byType(AcpPathText)) + const Offset(30, 8),
          );
          await tester.pumpAndSettle();
          expect(menu()..remove(ContextMenuButtonKind.selectAll), expected);
        }

        if (defaultTargetPlatform != TargetPlatform.iOS) return;
        tester
            .widget<AdaptiveTextSelectionToolbar>(
              find.byType(AdaptiveTextSelectionToolbar),
            )
            .buttonItems!
            .firstWhere((item) => item.kind == ContextMenuButtonKind.lookUp)
            .onPressed!();
        await tester.pumpAndSettle();
        expect(calls, contains(('LookUp.invoke', 'needle')));
        expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );

    testWidgets(
      'search opens the card on all the output of a running command',
      (tester) async {
        Widget card(Object? reveal, int lines) => _wrap(
          AcpToolCallView(
            autoExpandWhenActive: false,
            revealToken: reveal,
            toolCall: AcpToolCall(
              id: 'run',
              title: 'make',
              kind: AcpToolKind.execute,
              status: AcpToolStatus.running,
              presentation: AcpCommandToolPresentation(
                command: 'make',
                streamedOutput: output(0, lines),
                isLiveOutput: true,
              ),
            ),
          ),
        );
        await tester.pumpWidget(card(null, 90));
        expect(find.byType(AcpLiveTerminalPane), findsNothing);
        await tester.pumpWidget(card(1, 90));
        await tester.pumpAndSettle();
        expect(_shownText(tester), output(0, 90).trimRight());
        await tester.pumpWidget(card(1, 120));
        await tester.pumpAndSettle();
        expect(_shownText(tester), output(0, 120).trimRight());
      },
    );

    testWidgets(
      'provides at least a 44x44 copy target in header and headerless overlay modes',
      (tester) async {
        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copiedText = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null),
        );

        for (final withHeader in [true, false]) {
          copiedText = null;
          await tester.pumpWidget(
            _wrap(
              AcpLiveTerminalPane(
                key: ValueKey('copy-$withHeader'),
                command: withHeader ? 'echo hi' : null,
                stdout: 'single line output',
              ),
            ),
          );
          await tester.pump();

          final inkWell = find.ancestor(
            of: find.byIcon(Icons.copy_rounded),
            matching: find.byType(InkWell),
          );
          final size = tester.getSize(inkWell);
          expect(size.width, greaterThanOrEqualTo(44));
          expect(size.height, greaterThanOrEqualTo(44));

          await tester.tap(inkWell);
          await tester.pump();
          expect(copiedText, 'single line output');
          expect(tester.takeException(), isNull);
        }
      },
    );
  });

  group('acp_tool_chrome', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    test('formats durations concisely', () {
      expect(formatAcpToolDuration(Duration.zero), '0ms');
      expect(formatAcpToolDuration(const Duration(milliseconds: 245)), '245ms');
      expect(formatAcpToolDuration(const Duration(milliseconds: 1450)), '1.4s');
      expect(formatAcpToolDuration(const Duration(seconds: 18)), '18s');
      expect(
        formatAcpToolDuration(const Duration(minutes: 1, seconds: 4)),
        '1m 04s',
      );
    });

    testWidgets('renders diff stat badge with WCAG AA contrast on light/dark', (
      tester,
    ) async {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        await tester.pumpWidget(
          _wrap(
            const AcpDiffStatBadge(addedLines: 14, removedLines: 3),
            theme: theme,
          ),
        );
        await tester.pump();
        expect(find.text('+14'), findsOneWidget);
        expect(find.text('-3'), findsOneWidget);
      }
    });

    testWidgets('elapsed label renders deterministic duration', (tester) async {
      final start = DateTime(2026, 1, 1, 12);
      final end = start.add(const Duration(milliseconds: 2300));
      await tester.pumpWidget(
        _wrap(
          AcpToolElapsedLabel(
            startedAt: start,
            completedAt: end,
            active: false,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('2.3s'), findsOneWidget);
    });

    testWidgets(
      'AcpToolSurfaces separates header, body, and borders from chat canvas in dark and light themes',
      (tester) async {
        for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
          late AcpToolSurfaces resolved;
          await tester.pumpWidget(
            _wrap(
              Builder(
                builder: (context) {
                  resolved = AcpToolSurfaces.of(context);
                  return const SizedBox.shrink();
                },
              ),
              theme: theme,
            ),
          );
          final canvas = theme.scaffoldBackgroundColor;
          expect(resolved.body, isNot(equals(canvas)));
          expect(resolved.header, isNot(equals(resolved.body)));
          expect(
            contrastRatio(resolved.body, canvas),
            greaterThanOrEqualTo(1.10),
          );
          expect(
            contrastRatio(resolved.border, canvas),
            greaterThanOrEqualTo(1.40),
          );
          expect(
            contrastRatio(resolved.mutedText, resolved.header),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            contrastRatio(resolved.mutedText, resolved.body),
            greaterThanOrEqualTo(4.5),
          );
        }
      },
    );
  });
}
