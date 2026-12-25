// ignore_for_file: public_member_api_docs

import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';

/// Resolves every tapped push to [target].
class ResolvingPushController extends PushNotificationController {
  ResolvingPushController(this.target);

  PushNavigationTarget target;

  @override
  PushNotificationState build() =>
      const PushNotificationState(available: true, loaded: true);

  @override
  Future<PushNavigationTarget?> resolve(PushRemoteMessage message) async =>
      target;

  @override
  void reportVisibility({
    required bool foreground,
    int? viewedHostId,
    int? viewedConnectionId,
    PushNativeChat? viewedChat,
  }) {}
}

/// Records the window alerts it is asked to show or clear.
class RecordingLocalNotificationService extends LocalNotificationService {
  final shown =
      <
        ({
          int id,
          String title,
          String? subtitle,
          String body,
          TmuxAlertNotificationPayload payload,
        })
      >[];
  final cleared = <int>[];

  @override
  Future<void> showTmuxAlert({
    required int notificationId,
    required String title,
    required String body,
    required TmuxAlertNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency? urgency,
    TerminalNotificationSound? sound,
    Duration? timeout,
  }) async => shown.add((
    id: notificationId,
    title: title,
    subtitle: subtitle,
    body: body,
    payload: payload,
  ));

  @override
  Future<void> clearTerminalNotification(int notificationId) async =>
      cleared.add(notificationId);

  @override
  Future<void> clearWindowNotification(int notificationId) async =>
      cleared.add(notificationId);
}
