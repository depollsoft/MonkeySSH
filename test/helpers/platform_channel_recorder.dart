import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records the argument of every [method] call on the platform channel until
/// the test ends, for example `Clipboard.setData` or `HapticFeedback.vibrate`.
/// Each recorded call fails with [error] when it is set.
List<Object?> recordPlatformCalls(String method, {Exception? error}) {
  final calls = <Object?>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method != method) return null;
          calls.add(call.arguments);
          if (error != null) throw error;
          return null;
        });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return calls;
}
