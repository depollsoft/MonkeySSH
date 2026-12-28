// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/terminal_menu_style.dart';
import 'package:monkeyssh/presentation/widgets/terminal_overflow_submenu_button.dart';

/// Registers tests for terminal_overflow_submenu_button.dart.
void registerPresentationWidgetsTerminalOverflowSubmenuButtonTests() {
  group('terminal_overflow_submenu_button', () {
    // The terminal screen's own tests cover a menu at the end of the screen,
    // where the submenu has to open toward the start.
    testWidgets('opens toward the end of a menu that has room there', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: Builder(
                builder: (context) => MenuAnchor(
                  childFocusNode: TerminalMenuStyles.anchorFocusNode,
                  crossAxisUnconstrained: false,
                  style: TerminalMenuStyles.overflowMenuStyle(context),
                  menuChildren: [
                    TerminalOverflowSubmenuButton(
                      icon: Icons.tune_rounded,
                      label: 'Options',
                      menuChildren: [
                        MenuItemButton(
                          style: TerminalMenuStyles.overflowItemButtonStyle(
                            context,
                          ),
                          onPressed: () {},
                          child: const Text('Change theme'),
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

    testWidgets('shows and reads out a dot only while it has a status', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      for (final status in ['Agent updates available', null]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MenuBar(
                children: [
                  TerminalOverflowSubmenuButton(
                    icon: Icons.smart_toy_outlined,
                    label: 'Agents',
                    statusLabel: status,
                    menuChildren: const [Text('Agent management')],
                  ),
                ],
              ),
            ),
          ),
        );
        expect(
          tester.widget<Badge>(find.byType(Badge)).isLabelVisible,
          status != null,
        );
        expect(
          find.bySemanticsLabel(RegExp('Agent updates available')),
          status == null ? findsNothing : findsOneWidget,
        );
      }
      semantics.dispose();
    });

    testWidgets('preserves top and bottom screen margins on a short viewport', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(640, 320)
        ..devicePixelRatio = 1;
      addTearDown(() {
        tester.view
          ..resetPhysicalSize()
          ..resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.centerRight,
              child: Builder(
                builder: (context) => MenuAnchor(
                  childFocusNode: TerminalMenuStyles.anchorFocusNode,
                  crossAxisUnconstrained: false,
                  reservedPadding: const EdgeInsets.all(
                    TerminalMenuStyles.screenMargin,
                  ),
                  style: TerminalMenuStyles.overflowMenuStyle(context),
                  menuChildren: [
                    TerminalOverflowSubmenuButton(
                      icon: Icons.tune_rounded,
                      label: 'Options',
                      menuChildren: [
                        for (var i = 0; i < 12; i++)
                          MenuItemButton(
                            style: TerminalMenuStyles.overflowItemButtonStyle(
                              context,
                            ),
                            onPressed: () {},
                            child: Text('Option $i'),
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
