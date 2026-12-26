import 'dart:async';

import 'package:monkeyssh/domain/services/push/push_notification_context.dart';

/// Keeps the notification context in memory.
class MemoryPushContextStore implements PushNotificationContextStore {
  /// Creates the store with [stored] already in it.
  MemoryPushContextStore([this.stored]);

  /// The last context written, if any.
  String? stored;

  /// How often a context was written.
  int writes = 0;

  /// Holds writes back until it completes.
  Completer<void>? writeGate;

  @override
  Future<void> write(String encoded) async {
    await writeGate?.future;
    stored = encoded;
    writes++;
  }

  @override
  Future<String?> read() async => stored;

  @override
  Future<void> delete() async => stored = null;
}
