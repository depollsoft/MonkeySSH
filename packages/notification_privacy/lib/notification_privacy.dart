import 'package:flutter/services.dart';

/// Registered on the app engine and the Android FCM background engine.
const notificationPrivacyChannel = MethodChannel(
  'xyz.depollsoft.monkeyssh/notification_privacy',
);
