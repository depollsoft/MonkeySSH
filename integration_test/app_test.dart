import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/main.dart' as app;

Finder _desktopNavItem(String label) => find.widgetWithText(InkWell, label);
Future<void> _launchDesktopApp(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1400, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await app.main();
  await tester.pumpAndSettle(const Duration(seconds: 3));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('App Integration Tests', () {
    testWidgets('Home screen loads and shows navigation options', (
      tester,
    ) async {
      await _launchDesktopApp(tester);

      expect(find.text('MonkeySSH'), findsOneWidget);
      expect(_desktopNavItem('Hosts'), findsOneWidget);
      expect(_desktopNavItem('Connections'), findsOneWidget);
      expect(_desktopNavItem('Keys'), findsOneWidget);
      expect(_desktopNavItem('Snippets'), findsOneWidget);
      expect(_desktopNavItem('Settings'), findsOneWidget);
      expect(find.text('New Host'), findsOneWidget);
    });

    testWidgets('Navigate to Hosts screen', (tester) async {
      await _launchDesktopApp(tester);

      await tester.tap(_desktopNavItem('Hosts'));
      await tester.pumpAndSettle();

      expect(find.text('New Host'), findsOneWidget);
    });

    testWidgets('Navigate to Settings screen', (tester) async {
      await _launchDesktopApp(tester);

      await tester.tap(_desktopNavItem('Settings'));
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Appearance'), findsOneWidget);
      expect(find.text('Security'), findsOneWidget);
      expect(find.text('Terminal'), findsOneWidget);
    });

    testWidgets('Navigate to Keys screen', (tester) async {
      await _launchDesktopApp(tester);

      await tester.tap(_desktopNavItem('Keys'));
      await tester.pumpAndSettle();

      expect(find.text('SSH Keys'), findsOneWidget);
      expect(find.text('Add Key'), findsOneWidget);
    });

    testWidgets('Navigate to Snippets screen', (tester) async {
      await _launchDesktopApp(tester);

      await tester.tap(_desktopNavItem('Snippets'));
      await tester.pumpAndSettle();

      expect(find.text('Snippets'), findsOneWidget);
      expect(find.text('Add Snippet'), findsOneWidget);
    });
  });
}
