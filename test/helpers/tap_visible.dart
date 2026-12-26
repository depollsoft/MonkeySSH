import 'package:flutter_test/flutter_test.dart';

/// Scrolls [finder] into view and taps it, settling after each step.
Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}
