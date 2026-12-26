import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

/// Gives the test view [size] in logical pixels until the test ends.
void useViewSize(WidgetTester tester, Size size) {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// Gives the test surface [size] until the test ends.
Future<void> useSurfaceSize(WidgetTester tester, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}
