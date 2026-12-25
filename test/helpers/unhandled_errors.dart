import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

/// Runs [body] and checks that no error in its zone went unhandled.
Future<void> expectNoUnhandledErrors(Future<void> Function() body) async {
  final unhandled = <Object>[];
  final completed = Completer<void>();
  runZonedGuarded(() {
    Future<void>(() async {
      await body();
      await pumpEventQueue();
    }).then(completed.complete, onError: completed.completeError);
  }, (error, stack) => unhandled.add(error));
  await completed.future;
  expect(unhandled, isEmpty);
}
