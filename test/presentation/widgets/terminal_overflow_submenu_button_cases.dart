// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/terminal_menu_style.dart';
import 'package:monkeyssh/presentation/widgets/terminal_overflow_submenu_button.dart';

import '../../helpers/view_size.dart';

/// Opens a menu and the submenu in it that lists [labels]. Returns the
/// submenu's row.
Future<Finder> _openSubmenu(
  WidgetTester tester, {
  required Alignment alignment,
  required List<String> labels,
  EdgeInsets? reservedPadding,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: alignment,
          child: Builder(
            builder: (context) => MenuAnchor(
              childFocusNode: TerminalMenuStyles.anchorFocusNode,
              crossAxisUnconstrained: false,
              reservedPadding: reservedPadding,
              style: TerminalMenuStyles.overflowMenuStyle(context),
              menuChildren: [
                TerminalOverflowSubmenuButton(
                  icon: Icons.tune_rounded,
                  label: 'Options',
                  menuChildren: [
                    for (final label in labels)
                      MenuItemButton(
                        style: TerminalMenuStyles.overflowItemButtonStyle(
                          context,
                        ),
                        onPressed: () {},
                        child: Text(label),
                      ),
                  ],
                ),
              ],
              builder: (_, controller, _) => TextButton(
                onPressed: controller.open,
                child: const Text('Open menu'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open menu'));
  await tester.pumpAndSettle();
  final row = find.byType(SubmenuButton);
  await tester.tap(row);
  await tester.pumpAndSettle();
  return row;
}

/// Registers tests for terminal_overflow_submenu_button.dart.
void registerPresentationWidgetsTerminalOverflowSubmenuButtonTests() {
  group('terminal_overflow_submenu_button', () {
    // The terminal screen's own tests cover a menu at the end of the screen,
    // where the submenu has to open toward the start.
    testWidgets('opens toward the end of a menu that has room there', (
      tester,
    ) async {
      final row = await _openSubmenu(
        tester,
        alignment: Alignment.topLeft,
        labels: ['Change theme'],
      );

      expect(
        tester
            .getRect(find.widgetWithText(MenuItemButton, 'Change theme'))
            .left,
        closeTo(
          tester.getRect(row).right - TerminalMenuStyles.cascadeOverlap,
          0.5,
        ),
      );
      expect(
        find.descendant(of: row, matching: find.byIcon(Icons.arrow_right)),
        findsOneWidget,
      );
    });

    testWidgets('preserves top and bottom screen margins on a short viewport', (
      tester,
    ) async {
      useViewSize(tester, const Size(640, 320));

      await _openSubmenu(
        tester,
        alignment: Alignment.centerRight,
        reservedPadding: const EdgeInsets.all(TerminalMenuStyles.screenMargin),
        labels: [for (var i = 0; i < 12; i++) 'Option $i'],
      );

      final panel = tester.getRect(
        find
            .ancestor(
              of: find.widgetWithText(MenuItemButton, 'Option 0'),
              matching: find.byType(SingleChildScrollView),
            )
            .first,
      );
      expect(panel.top, greaterThanOrEqualTo(TerminalMenuStyles.screenMargin));
      expect(
        panel.bottom,
        lessThanOrEqualTo(320 - TerminalMenuStyles.screenMargin),
      );
    });
  });
}
