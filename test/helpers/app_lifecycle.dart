import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

/// Reports the states a device reports as the app leaves the screen.
void sendToBackground(WidgetTester tester) => const [
  AppLifecycleState.inactive,
  AppLifecycleState.hidden,
  AppLifecycleState.paused,
].forEach(tester.binding.handleAppLifecycleStateChanged);

/// Reports the states a device reports as the app returns to the screen.
void returnToForeground(WidgetTester tester) => const [
  AppLifecycleState.hidden,
  AppLifecycleState.inactive,
  AppLifecycleState.resumed,
].forEach(tester.binding.handleAppLifecycleStateChanged);
