import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Creates a temporary directory whose name starts with [prefix] and deletes it
/// after the test. Its calls are sync so that it works inside `testWidgets`.
Directory createTestDirectory(String prefix) {
  final directory = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory;
}
