import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

/// The payload a tapped push notification carries back to the app: the
/// encrypted payload, which the app opens as it opens an FCM tap.
String pushTapPayload(String encryptedPayload) =>
    jsonEncode({'type': 'monkeyssh-push', 'p': encryptedPayload});

/// The encrypted payload of a tapped push notification, or null when
/// [notificationPayload] belongs to another kind of notification.
String? decodePushTapPayload(String? notificationPayload) {
  if (notificationPayload == null || notificationPayload.isEmpty) return null;
  try {
    final decoded = jsonDecode(notificationPayload);
    if (decoded is Map<String, Object?> &&
        decoded['type'] == 'monkeyssh-push' &&
        decoded['p'] is String) {
      return decoded['p']! as String;
    }
  } on FormatException {
    return null;
  }
  return null;
}

// Android lists notification groups but omits tap payloads. Give each actual
// preview a unique opaque group, without changing its replacement (id, tag).
// A device can recognize one host's previews without storing any content.
final _questionGroup = RegExp(r'^q1:([0-9a-f-]{36}):[0-9a-f]{64}$');

/// A fresh marker for one Android preview, never the fallback alert.
String questionPreviewGroup(String hostRef) {
  final nonce = const Uuid().v4();
  return _groupForHost(nonce, hostRef);
}

String _groupForHost(String nonce, String hostRef) =>
    'q1:$nonce:${sha256.convert(utf8.encode('$nonce\n$hostRef'))}';

/// Whether this is a preview, optionally restricted to one opaque host.
bool isQuestionPreviewGroup(String? group, {String? hostRef}) {
  final match = _questionGroup.firstMatch(group ?? '');
  return match != null &&
      (hostRef == null || _groupForHost(match[1]!, hostRef) == group);
}
