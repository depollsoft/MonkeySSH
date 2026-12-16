import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../agent_notification_privacy.dart';
import '../local_notification_service.dart';
import 'push_crypto.dart';
import 'push_event.dart';
import 'push_notification_context.dart';
import 'push_notification_service.dart';
import 'push_notification_text.dart';
import 'push_tap_payload.dart';

/// Android receives pushes as data only and shows them itself, so the
/// notification can name the host and agent (docs/push-notifications.md, "FCM
/// message"). Registered at startup; FlutterFire calls it in a background
/// isolate whenever a push arrives while the app is not in the foreground.
void registerPushBackgroundMessageHandler() {
  FirebaseMessaging.onBackgroundMessage(handlePushBackgroundMessage);
}

/// The FlutterFire background entry point. A message with a notification of
/// its own (from a push function that predates data-only Android messages) is
/// already shown by the system, so it is not posted again.
@pragma('vm:entry-point')
Future<void> handlePushBackgroundMessage(RemoteMessage message) async {
  if (message.notification != null) return;
  await showPushNotificationFromData(message.data);
}

/// A push notification ready to post.
@immutable
class PushNotificationPost {
  /// Creates a post.
  const PushNotificationPost({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    required this.tapPayload,
    this.preview,
    this.previewGroup,
    this.timestamp,
    this.replaces = const [],
  });

  /// The window's notification slot for the kind (its request slot for an
  /// approval or question, else the other), shared with the app's own
  /// notifications for that window, so a push replaces what the app raised
  /// there and a newer push replaces an older one. Without the host's id,
  /// stable per collapse key instead.
  final int id;

  /// Slots cleared before posting when they hold a notification the app
  /// raised: a request push clears the bell or notice the app put in the
  /// window's other slot before the program reported the request, but never
  /// a push there (which may be newer).
  final List<int> replaces;

  /// What happened; picks the channel.
  final PushEventKind kind;

  /// The title.
  final String title;

  /// The body.
  final String body;

  /// What a tap hands back to the app (see [pushTapPayload]).
  final String tapPayload;

  /// Resolve only at presentation, after channel setup and replacement work.
  /// The generic body and tap payload never contain decrypted questions.
  final Future<String?> Function()? preview;

  /// Opaque removal marker used only when a preview is displayed.
  final String? previewGroup;

  /// When the host saw the event.
  final DateTime? timestamp;
}

/// Posts a [PushNotificationPost].
typedef PushNotificationPoster = Future<void> Function(PushNotificationPost);

/// A decrypted window-close clear event ready to remove matching delivered
/// notifications on Android.
@immutable
class PushNotificationClearRequest {
  /// Creates a clear request.
  const PushNotificationClearRequest({
    required this.hostRef,
    required this.sessionName,
    required this.windowId,
    required this.timestamp,
    required this.seed,
    this.hostId,
    this.bridgeId,
  });

  /// The host reference from the clear payload.
  final String hostRef;

  /// The MonkeyMux session name.
  final String sessionName;

  /// The closed MonkeyMux window id (such as `@3`).
  final String windowId;

  /// When the host closed the window; pushes newer than this stay.
  final DateTime timestamp;

  /// The device's 32-byte X25519 private key, used to inspect active pushes.
  final Uint8List seed;

  /// The saved host id for [hostRef], when known, used to match local alerts.
  final int? hostId;

  /// The closed native ACP bridge id, when the closed window was a native
  /// agent window.
  final String? bridgeId;
}

/// Removes active notifications matching a [PushNotificationClearRequest].
typedef PushNotificationClearer = Future<void> Function(
  PushNotificationClearRequest,
);

/// Builds and posts the notification for a data-only push: the decrypted text
/// when this phone's context opens the payload, otherwise the generic text
/// for the clear-text kind `k`. A `clear` push never posts a notification and
/// instead removes active notifications for the closed window. Data from
/// anything but a MonkeySSH push is ignored.
Future<void> showPushNotificationFromData(
  Map<String, dynamic> data, {
  PushNotificationContextStore store =
      const PlatformPushNotificationContextStore(),
  Future<AgentAlertOptions> Function() readOptions = readAgentAlertOptions,
  DateTime Function()? now,
  PushNotificationPoster? post,
  PushNotificationClearer? clear,
}) async {
  final payload = data['p'];
  final clearKind = PushEventKind.tryParse(data['k']);
  if (data['v'] != '1' || payload is! String || payload.isEmpty) return;
  if (clearKind == null) return;
  final collapse = data['c'] is String ? data['c'] as String : payload;

  var kind = clearKind;
  var text = genericPushNotificationText(clearKind);
  var id = pushNotificationIdFor(collapse);
  var replaces = const <int>[];
  DateTime? timestamp;
  final opened = await _openPayload(store, payload);
  if (clearKind == PushEventKind.clear ||
      opened?.event.kind == PushEventKind.clear) {
    if (opened != null &&
        opened.event.kind == PushEventKind.clear &&
        opened.event.sessionName != null &&
        opened.event.windowId != null) {
      await (clear ?? _clearWithPlugin)(
        PushNotificationClearRequest(
          hostRef: opened.event.hostRef,
          sessionName: opened.event.sessionName!,
          windowId: opened.event.windowId!,
          timestamp: opened.event.timestamp,
          seed: opened.seed,
          hostId: opened.hostId,
          bridgeId: opened.event.bridgeId,
        ),
      );
    }
    return;
  }
  if (opened != null) {
    // A host's registration can still ask for a kind turned off while it
    // was out of reach; what the user turned off does not show.
    if (!opened.allowed) return;
    kind = opened.event.kind;
    text = pushNotificationText(opened.event, hostLabel: opened.hostLabel);
    timestamp = opened.event.timestamp;
    final hostId = opened.hostId;
    final session = opened.event.sessionName;
    final window = opened.event.windowId;
    if (hostId != null && session != null && window != null) {
      final request =
          kind == PushEventKind.permission || kind == PushEventKind.input;
      // An alert from a window waiting on the user goes where the app puts
      // its own bell then.
      id = buildWindowNotificationId(
        hostId,
        session,
        window,
        request: request || opened.event.request,
      );
      // The bell the app raised for this request, before the program
      // reported it, is in the other slot.
      if (request) {
        replaces = [buildWindowNotificationId(hostId, session, window)];
      }
    }
  }
  await (post ?? _postWithPlugin)(
    PushNotificationPost(
      id: id,
      kind: kind,
      title: text.title,
      body: text.body,
      tapPayload: pushTapPayload(payload),
      previewGroup: opened?.event.question == null
          ? null
          : questionPreviewGroup(opened!.event.hostRef),
      preview:
          clearKind != PushEventKind.input || opened?.event.question == null
          ? null
          : () async {
              try {
                // A background engine has no live app state. Bracket the
                // final context read with fresh protected consent for this
                // host. Revocation, a PIN or a lock can race decryption.
                final hostId = opened?.hostId;
                if (hostId == null) return null;
                final before = (await readOptions()).forHost(hostId);
                if (!before.previews) return null;
                final current = await _openPayload(store, payload);
                if (current == null ||
                    !current.allowed ||
                    current.hostId != hostId ||
                    !current.previewAllowed) {
                  return null;
                }
                final after = (await readOptions()).forHost(hostId);
                if (before.epoch != after.epoch) return null;
                return current.event.preview(
                  after,
                  current.deviceId,
                  (now ?? DateTime.now)(),
                );
              } on Object {
                return null;
              }
            },
      timestamp: timestamp,
      replaces: replaces,
    ),
  );
}

Future<
  ({
    PushEvent event,
    Uint8List seed,
    String? hostLabel,
    int? hostId,
    bool allowed,
    String? deviceId,
    bool previewAllowed,
  })?
>
_openPayload(PushNotificationContextStore store, String payload) async {
  try {
    final context = PushNotificationContext.decode(await store.read());
    if (context == null) return null;
    final device = await pushDeviceKeyPairFromSeed(context.seed);
    final plaintext = await openPushPayload(device: device, payload: payload);
    final event = plaintext == null ? null : PushEvent.tryParse(plaintext);
    if (event == null) return null;
    return (
      event: event,
      seed: context.seed,
      hostLabel: context.hosts[event.hostRef],
      hostId: context.hostIds[event.hostRef],
      allowed: context.allows(event),
      deviceId: context.deviceId,
      previewAllowed:
          context.hosts.containsKey(event.hostRef) &&
          context.allowed[event.hostRef]?.contains('attention') == true,
    );
  } on Object {
    return null;
  }
}

/// Returns the active notifications that belong to the closed window named by
/// [request].
Future<List<ActiveNotification>> matchingActiveNotificationsForClear(
  Iterable<ActiveNotification> active,
  PushNotificationClearRequest request,
) async {
  final device = await pushDeviceKeyPairFromSeed(request.seed);
  final matched = <ActiveNotification>[];
  for (final notification in active) {
    final id = notification.id;
    final payload = notification.payload;
    if (id == null || payload == null || payload.isEmpty) continue;
    final pushPayload = decodePushTapPayload(payload);
    if (pushPayload != null) {
      final plaintext = await openPushPayload(
        device: device,
        payload: pushPayload,
      );
      final event = plaintext == null ? null : PushEvent.tryParse(plaintext);
      if (event != null &&
          event.kind != PushEventKind.clear &&
          event.kind != PushEventKind.test &&
          event.hostRef == request.hostRef &&
          event.sessionName == request.sessionName &&
          event.windowId == request.windowId &&
          !event.timestamp.isAfter(request.timestamp)) {
        matched.add(notification);
      }
      continue;
    }
    final hostId = request.hostId;
    if (hostId == null) continue;
    if (TmuxAlertNotificationPayload.decode(payload) case final alert?) {
      if (alert.hostId == hostId &&
          alert.tmuxSessionName == request.sessionName &&
          alert.windowId == request.windowId) {
        matched.add(notification);
      }
      continue;
    }
    if (TerminalNotificationPayload.decode(payload) case final notice?) {
      if (notice.hostId == hostId &&
          notice.tmuxSessionName == request.sessionName &&
          notice.tmuxWindowId == request.windowId) {
        matched.add(notification);
      }
      continue;
    }
    if (AcpNotificationPayload.decode(payload) case final chat?) {
      if (chat.hostId == hostId &&
          ((request.bridgeId != null && chat.bridgeId == request.bridgeId) ||
              (chat.tmuxSessionName == request.sessionName &&
                  chat.tmuxWindowId == request.windowId))) {
        matched.add(notification);
      }
    }
  }
  return matched;
}

/// Filters [matched] to only the notifications that still occupy the same
/// `(id, tag)` with the same payload in [current], so a newer notification
/// that replaced a slot while payloads were being decrypted is never cancelled.
List<ActiveNotification> confirmedActiveNotificationsForClear(
  Iterable<ActiveNotification> matched,
  Iterable<ActiveNotification> current,
) => [
  for (final notification in matched)
    if (current.any(
      (active) =>
          active.id == notification.id &&
          active.tag == notification.tag &&
          active.payload == notification.payload,
    ))
      notification,
];

Future<void> _clearWithPlugin(PushNotificationClearRequest request) async {
  try {
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_notification_monkey'),
      ),
    );
    final active = await activeNotificationsWithRoutes(plugin);
    final matched = await matchingActiveNotificationsForClear(active, request);
    if (matched.isEmpty) return;
    // Revalidate immediately before cancelling each notification so a newer
    // push that took the same (id, tag) during decryption stays.
    final latest = await activeNotificationsWithRoutes(plugin);
    for (final notification in confirmedActiveNotificationsForClear(
      matched,
      latest,
    )) {
      await plugin.cancel(id: notification.id!, tag: notification.tag);
    }
  } on MissingPluginException {
    // Tests run without platform plugins.
  } on PlatformException {
    // Best effort: what could not be removed stays until cleared.
  }
}

/// A 31-bit notification id derived from [collapse] (FNV-1a), stable across
/// isolates and runs.
int pushNotificationIdFor(String collapse) {
  var hash = 0x811c9dc5;
  for (final unit in utf8.encode(collapse)) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return hash & 0x7fffffff;
}

Future<void> _postWithPlugin(PushNotificationPost post) async {
  try {
    await installPushNotificationChannels();
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('ic_notification_monkey'),
      ),
    );
    if (post.replaces.isNotEmpty) {
      try {
        final active = await plugin.getActiveNotifications();
        for (final slot in localNotificationSlots(active, post.replaces)) {
          await plugin.cancel(id: slot.id!, tag: slot.tag);
        }
      } on PlatformException {
        // Without the list, leave the other slot as it is.
      }
    }
    final attention = switch (post.kind) {
      PushEventKind.permission ||
      PushEventKind.input ||
      PushEventKind.test => true,
      PushEventKind.finished ||
      PushEventKind.alert ||
      PushEventKind.clear => false,
    };
    final preview = await post.preview?.call();
    await plugin.show(
      id: post.id,
      title: post.title,
      body: preview ?? post.body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          attention ? pushAgentAttentionChannelId : pushAgentUpdatesChannelId,
          attention ? 'Agent attention' : 'Agent updates',
          importance: attention
              ? Importance.high
              : Importance.defaultImportance,
          priority: attention ? Priority.high : Priority.defaultPriority,
          groupKey: preview == null ? null : post.previewGroup,
          visibility: preview == null ? null : NotificationVisibility.secret,
          styleInformation: preview == null
              ? null
              : BigTextStyleInformation(preview),
          icon: 'ic_notification_monkey',
          category: attention
              ? AndroidNotificationCategory.reminder
              : AndroidNotificationCategory.status,
          when: post.timestamp?.millisecondsSinceEpoch,
          showWhen: post.timestamp != null,
        ),
      ),
      payload: post.tapPayload,
    );
    // Close the race with a revocation that completed while show() was in
    // flight. Never remove a replacement using the same notification ID.
    if (preview != null &&
        post.previewGroup != null &&
        await post.preview?.call() == null) {
      final active = await plugin.getActiveNotifications();
      if (active.any(
        (item) =>
            item.id == post.id &&
            item.tag == null &&
            item.groupKey == post.previewGroup,
      )) {
        await plugin.cancel(id: post.id);
      }
    }
  } on MissingPluginException {
    // Tests run without platform plugins.
  }
}
