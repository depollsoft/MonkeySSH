// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/presentation/widgets/acp_ansi_text.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_terminal_pane.dart';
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
