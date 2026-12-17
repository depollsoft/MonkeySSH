import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/widgets/monkeymux_offer_sheet.dart';

import 'terminal_port_forwards_sheet_cases.dart';
import 'tmux_alert_tracker_cases.dart';
import 'tmux_window_loader_cases.dart';
import 'tmux_window_navigator_cases.dart';

void main() {
  registerTmuxWindowLoaderTests();
  registerTmuxAlertTrackerTests();
  registerTmuxWindowNavigatorTests();
  registerTerminalPortForwardsSheetTests();

  group('monkeymux_offer_sheet', () {
    Future<bool?> answer(WidgetTester tester, String buttonKey) async {
      bool? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showMonkeyMuxOfferSheet(
                context,
                hostLabel: 'Proj Alpha',
                sessionName: 'proj-alpha',
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('use MonkeyMux?'), findsOneWidget);
      expect(find.text('Proj Alpha'), findsOneWidget);
      // The upload and the workspace it opens are stated before agreeing.
      expect(find.textContaining('~/.monkeyssh', findRichText: true), findsOne);
      expect(
        find.textContaining('opens workspace proj-alpha', findRichText: true),
        findsOne,
      );
      final action = find.byKey(ValueKey(buttonKey));
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      await tester.tap(action);
      await tester.pumpAndSettle();
      return result;
    }

    testWidgets(
      'large text keeps the upload explanation and decline action reachable',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(340, 740);
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = 1.45;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        expect(await answer(tester, 'monkeymux-offer-decline'), isFalse);
      },
    );

    testWidgets('choosing MonkeyMux answers true', (tester) async {
      expect(await answer(tester, 'monkeymux-offer-accept'), isTrue);
    });

    testWidgets('not now answers false', (tester) async {
      expect(await answer(tester, 'monkeymux-offer-decline'), isFalse);
    });
  });
}
