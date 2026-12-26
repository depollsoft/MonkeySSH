import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_directory.dart';

/// Channel of the system share sheet.
const shareChannel = 'dev.fluttercommunity.plus/share';

/// Makes [picker] the app's file picker until the test ends.
void useFilePicker(FilePickerPlatform picker) {
  final previous = FilePickerPlatform.instance;
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = previous);
}

/// Answers calls on the method channel [name] until the test ends.
void mockMethodChannel(
  WidgetTester tester,
  String name,
  Future<Object?>? Function(MethodCall call) handler,
) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final channel = MethodChannel(name);
  messenger.setMockMethodCallHandler(channel, handler);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

/// Creates a temporary directory that path_provider gives for every path.
Directory useAppDirectory(WidgetTester tester, String prefix) {
  final directory = createTestDirectory(prefix);
  mockMethodChannel(
    tester,
    'plugins.flutter.io/path_provider',
    (_) async => directory.path,
  );
  return directory;
}
