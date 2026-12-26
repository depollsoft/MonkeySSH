// ignore_for_file: public_member_api_docs

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/presentation/widgets/acp_floating_surface.dart';

const _surfaceKey = ValueKey('floating-surface');

Widget _harness(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: Scaffold(body: Center(child: child)),
);

/// The default themes and every terminal-derived one.
List<(String, ThemeData)> _themes() => [
  ('default dark', FluttyTheme.dark),
  ('default light', FluttyTheme.light),
  for (final terminalTheme in TerminalThemes.all)
    (
      terminalTheme.name,
      FluttyTheme.fromTerminalTheme(
        terminalTheme,
        brightness: terminalTheme.isDark ? Brightness.dark : Brightness.light,
      ),
    ),
];

/// The contrast of [ink] as it shows over [fill].
double _contrastOn(Color ink, Color fill) =>
    contrastRatio(Color.alphaBlend(ink, fill), fill);

/// WCAG AA, or what the theme's own cards give [ink] when that is less, as
/// in a terminal theme that is low-contrast by design.
double _floor(Color ink, ColorScheme scheme) =>
    math.min(4.5, _contrastOn(ink, scheme.surfaceContainerHighest)) - 0.01;

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  group('AcpFloatingSurface', () {
    testWidgets('is opaque, flat on dark and lightly shadowed on light', (
      tester,
    ) async {
      BoxDecoration decoration() =>
          tester.widget<DecoratedBox>(find.byKey(_surfaceKey)).decoration
              as BoxDecoration;
      Future<void> pump(ThemeData theme) async {
        await tester.pumpWidget(
          _harness(
            const AcpFloatingSurface(
              surfaceKey: _surfaceKey,
              child: SizedBox.square(dimension: 48),
            ),
            theme: theme,
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump(FluttyTheme.dark);
      expect(decoration().color!.a, 1);
      expect(decoration().boxShadow, isEmpty);
      expect(find.byType(BackdropFilter), findsNothing);

      await pump(FluttyTheme.light);
      expect(decoration().color!.a, 1);
      expect(decoration().boxShadow, isNotEmpty);
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets('takes taps on the surface and its border, not around it', (
      tester,
    ) async {
      var behindTaps = 0;
      await tester.pumpWidget(
        _harness(
          SizedBox(
            width: 300,
            height: 120,
            child: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => behindTaps++,
                ),
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: AcpFloatingSurface(
                    surfaceKey: _surfaceKey,
                    child: SizedBox.expand(),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final card = tester.getRect(find.byKey(_surfaceKey));

      await tester.tapAt(card.center);
      await tester.tapAt(Offset(card.left + 0.5, card.center.dy));
      expect(behindTaps, 0);

      await tester.tapAt(Offset(card.left - 10, card.center.dy));
      expect(behindTaps, 1);
    });

    test('keeps primary and muted text legible, tinted or not', () {
      for (final (name, theme) in _themes()) {
        final scheme = theme.colorScheme;
        final dark = scheme.brightness == Brightness.dark;
        final fills = [
          resolveAcpFloatingSurfaceColor(scheme),
          // Shell mode and attached MCP context, as the dock tints them.
          resolveAcpFloatingSurfaceColor(
            scheme,
            tint: scheme.tertiary,
            tintOpacity: dark ? 0.06 : 0.08,
          ),
          resolveAcpFloatingSurfaceColor(
            scheme,
            tint: scheme.primary,
            tintOpacity: dark ? 0.11 : 0.06,
          ),
          // Far more than any text could keep its contrast on.
          resolveAcpFloatingSurfaceColor(
            scheme,
            tint: scheme.onSurface,
            tintOpacity: 0.6,
          ),
        ];
        for (final fill in fills) {
          for (final ink in [scheme.onSurface, scheme.onSurfaceVariant]) {
            expect(
              _contrastOn(ink, fill),
              greaterThanOrEqualTo(_floor(ink, scheme)),
              reason: name,
            );
          }
        }
      }
    });

    test('still tints where the text has room for it', () {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        final scheme = theme.colorScheme;
        final plain = resolveAcpFloatingSurfaceColor(scheme);
        expect(
          resolveAcpFloatingSurfaceColor(
            scheme,
            tint: scheme.tertiary,
            tintOpacity: 0.06,
          ),
          isNot(plain),
        );
        expect(
          resolveAcpFloatingSurfaceColor(
            scheme,
            tint: scheme.primary,
            tintOpacity: 0.06,
          ),
          isNot(plain),
        );
      }
    });

    // The dock's cards hold text buttons in the theme's accent, such as
    // Reopen on a form the user closed.
    testWidgets("keeps a text button's accent legible", (tester) async {
      final themes = _themes();
      // Every theme in one tree, each mounted fresh, so nothing animates.
      await tester.pumpWidget(
        _harness(
          SingleChildScrollView(
            child: Column(
              children: [
                for (final (index, (_, theme)) in themes.indexed)
                  Theme(
                    data: theme,
                    child: AcpFloatingSurface(
                      surfaceKey: ValueKey(index),
                      child: TextButton(
                        onPressed: () {},
                        child: const Text('Reopen'),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );

      for (final (index, (name, theme)) in themes.indexed) {
        final surface = find.byKey(ValueKey(index));
        final fill =
            (tester.widget<DecoratedBox>(surface).decoration as BoxDecoration)
                .color!;
        final label = tester.renderObject<RenderParagraph>(
          find.descendant(of: surface, matching: find.text('Reopen')),
        );
        final ink = label.text.style!.color!;
        expect(
          _contrastOn(ink, fill),
          greaterThanOrEqualTo(_floor(ink, theme.colorScheme)),
          reason: name,
        );
      }
    });
  });
}
