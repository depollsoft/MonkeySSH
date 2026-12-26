import 'dart:async';

import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';

/// Push messages a test delivers, or taps on through [opened].
class FakePushMessagingGateway implements PushMessagingGateway {
  /// Messages that arrive while the app is open.
  final messages = StreamController<PushRemoteMessage>.broadcast();

  /// Notifications the user tapped.
  final opened = StreamController<PushRemoteMessage>.broadcast();

  /// The notification whose tap started the app.
  PushRemoteMessage? initial;

  /// Closes [messages] and [opened].
  Future<void> close() async {
    await messages.close();
    await opened.close();
  }

  @override
  Stream<PushRemoteMessage> get onMessage => messages.stream;

  @override
  Stream<PushRemoteMessage> get onMessageOpenedApp => opened.stream;

  @override
  Future<PushRemoteMessage?> getInitialMessage() async => initial;

  @override
  Stream<String> get onRegistered => const Stream<String>.empty();

  @override
  Future<void> unregisterInstallation({bool forRepair = false}) async {}

  @override
  Future<void> deleteInstallation() async {}

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<String?> registerInstallation() async => null;

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
  }) => throw UnimplementedError();

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> setAutoInitEnabled({required bool enabled}) async {}
}
