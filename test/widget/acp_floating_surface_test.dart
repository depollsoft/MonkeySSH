// ignore_for_file: public_member_api_docs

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

    test('keeps text at WCAG AA, or at the theme\'s own card contrast', () {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        final scheme = theme.colorScheme;
        final fill = resolveAcpFloatingSurfaceColor(scheme);
        expect(
          contrastRatio(scheme.onSurface, fill),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          contrastRatio(scheme.onSurfaceVariant, fill),
          greaterThanOrEqualTo(4.5),
        );
      }

      // A terminal theme that is low-contrast by design, such as Solarized,
      // is never made worse than its own cards.
      for (final terminalTheme in TerminalThemes.all) {
        final scheme = FluttyTheme.fromTerminalTheme(
          terminalTheme,
          brightness: terminalTheme.isDark ? Brightness.dark : Brightness.light,
        ).colorScheme;
        final fill = resolveAcpFloatingSurfaceColor(scheme);
        final card = scheme.surfaceContainerHighest;
        for (final ink in [scheme.onSurface, scheme.onSurfaceVariant]) {
          final onCard = contrastRatio(ink, card);
          expect(
            contrastRatio(ink, fill),
            greaterThanOrEqualTo(onCard < 4.5 ? onCard - 0.01 : 4.5),
            reason: terminalTheme.name,
          );
        }
      }
    });
  });
}
