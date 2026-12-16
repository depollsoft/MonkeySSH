import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/tmux_state.dart';
import 'acp_notification_buttons.dart';
import 'app_permission_service.dart';
import 'diagnostics_log_service.dart';
import 'push/push_notification_service.dart'
    show pushAgentAttentionChannelId, pushAgentUpdatesChannelId;
import 'push/push_tap_payload.dart';
import 'serial_task_queue.dart';
import 'terminal_notification.dart';

/// Local notification channel used for tmux activity alerts.
const tmuxAlertNotificationChannelId = 'tmux-alerts';

/// Normal-priority, system-sound notification channel.
const terminalNotificationChannelId = 'terminal-notifications-normal-system-v3';

/// Low-priority, system-sound notification channel.
const terminalNotificationLowChannelId = 'terminal-notifications-low-system-v2';

/// Critical-priority, system-sound notification channel.
const terminalNotificationCriticalChannelId =
    'terminal-notifications-critical-system-v2';

/// Normal-priority notification channel with sound disabled at channel level.
const terminalNotificationSilentChannelId =
    'terminal-notifications-normal-silent-v2';

/// Low-priority notification channel with sound disabled at channel level.
const terminalNotificationLowSilentChannelId =
    'terminal-notifications-low-silent-v2';

/// Critical-priority notification channel with sound disabled at channel level.
const terminalNotificationCriticalSilentChannelId =
    'terminal-notifications-critical-silent-v2';

/// Local notification channel used for ACP agent completion/permission
/// alerts shown only while the app is backgrounded.
const acpNotificationChannelId = 'acp-notifications';
const _androidNotificationIcon = 'ic_notification_monkey';

/// Builds native details for a terminal notification's protocol metadata.
///
/// [subtitle] is the routing context shown beneath the title: the Darwin
/// subtitle line and the Android header sub-text.
NotificationDetails buildTerminalNotificationDetails({
  required TerminalNotificationUrgency urgency,
  required TerminalNotificationSound sound,
  Duration? timeout,
  String? subtitle,
}) {
  final (
    systemChannelId,
    silentChannelId,
    channelName,
    importance,
    priority,
    interruptionLevel,
  ) = switch (urgency) {
    TerminalNotificationUrgency.low => (
      terminalNotificationLowChannelId,
      terminalNotificationLowSilentChannelId,
      'Quiet terminal notifications',
      Importance.low,
      Priority.low,
      InterruptionLevel.passive,
    ),
    TerminalNotificationUrgency.normal => (
      terminalNotificationChannelId,
      terminalNotificationSilentChannelId,
      'Terminal notifications',
      Importance.defaultImportance,
      Priority.defaultPriority,
      InterruptionLevel.active,
    ),
    TerminalNotificationUrgency.critical => (
      terminalNotificationCriticalChannelId,
      terminalNotificationCriticalSilentChannelId,
      'Critical terminal notifications',
      Importance.max,
      Priority.max,
      // Critical Alerts require a restricted Apple entitlement. Active is the
      // highest portable level that does not silently expand app capabilities.
      InterruptionLevel.active,
    ),
  };
  final playsSound = sound == TerminalNotificationSound.system;
  final androidDetails = AndroidNotificationDetails(
    playsSound ? systemChannelId : silentChannelId,
    playsSound ? channelName : 'Silent $channelName',
    channelDescription: 'Notifications sent by the remote shell.',
    importance: importance,
    priority: priority,
    icon: _androidNotificationIcon,
    playSound: playsSound,
    silent: !playsSound,
    timeoutAfter: timeout?.inMilliseconds,
    subText: subtitle,
  );
  final darwinDetails = DarwinNotificationDetails(
    presentAlert: true,
    presentBadge: false,
    presentSound: playsSound,
    interruptionLevel: interruptionLevel,
    subtitle: subtitle,
  );
  return NotificationDetails(
    android: androidDetails,
    iOS: darwinDetails,
    macOS: darwinDetails,
  );
}

const _disableNotificationsForStoreScreenshots = bool.fromEnvironment(
  'STORE_SCREENSHOT_DISABLE_NOTIFICATIONS',
);

/// Separator between the context parts of a notification subtitle.
const notificationSubtitleSeparator = ' · ';

/// Joins the context shown under a notification title so the user can tell
/// where a tap will land before tapping.
///
/// Blank parts, parts that repeat an earlier part, and parts that merely
/// repeat [title] are dropped (case-insensitively, whitespace-collapsed) so
/// the subtitle only ever adds information. Returns `null` when nothing is
/// left, which leaves the platform subtitle slot unused.
String? buildNotificationSubtitle(Iterable<String?> parts, {String? title}) {
  final normalizedTitle = _normalizeNotificationLabel(title ?? '');
  final seen = <String>{if (normalizedTitle.isNotEmpty) normalizedTitle};
  final kept = <String>[];
  for (final part in parts) {
    final label = _collapseNotificationLabel(part ?? '');
    if (label.isEmpty) continue;
    if (!seen.add(_normalizeNotificationLabel(label))) continue;
    kept.add(label);
  }
  return kept.isEmpty ? null : kept.join(notificationSubtitleSeparator);
}

String _collapseNotificationLabel(String value) =>
    value.replaceAll(RegExp(r'\s+'), ' ').trim();

String _normalizeNotificationLabel(String value) =>
    _collapseNotificationLabel(value).toLowerCase();

/// Payload attached to a tmux alert notification.
@immutable
class TmuxAlertNotificationPayload {
  /// Creates a new [TmuxAlertNotificationPayload].
  const TmuxAlertNotificationPayload({
    required this.hostId,
    required this.connectionId,
    required this.tmuxSessionName,
    required this.windowIndex,
    this.windowId,
  });

  static const _type = 'tmux-alert';
  static const _version = 1;

  /// Host that owns the alerted connection.
  final int hostId;

  /// Existing SSH connection that produced the alert.
  final int connectionId;

  /// tmux session containing the alerted window.
  final String tmuxSessionName;

  /// tmux window index that needs attention.
  final int windowIndex;

  /// Stable tmux window ID that needs attention, when available.
  final String? windowId;

  /// Encodes this payload for the notification plugin.
  String encode() => jsonEncode(<String, Object>{
    'type': _type,
    'version': _version,
    'hostId': hostId,
    'connectionId': connectionId,
    'tmuxSessionName': tmuxSessionName,
    'windowIndex': windowIndex,
    'windowId': ?windowId,
  });

  /// Decodes a notification payload, returning `null` for other payload types.
  static TmuxAlertNotificationPayload? decode(String? payload) {
    if (payload == null || payload.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, Object?> ||
          decoded['type'] != _type ||
          decoded['version'] != _version) {
        return null;
      }
      final hostId = decoded['hostId'];
      final connectionId = decoded['connectionId'];
      final tmuxSessionName = decoded['tmuxSessionName'];
      final windowIndex = decoded['windowIndex'];
      final windowId = decoded['windowId'];
      final stableWindowId = windowId is String && isValidTmuxWindowId(windowId)
          ? windowId
          : null;
      if (hostId is! int ||
          connectionId is! int ||
          tmuxSessionName is! String ||
          tmuxSessionName.trim().isEmpty ||
          windowIndex is! int ||
          (windowId != null && stableWindowId == null)) {
        return null;
      }
      return TmuxAlertNotificationPayload(
        hostId: hostId,
        connectionId: connectionId,
        tmuxSessionName: tmuxSessionName,
        windowIndex: windowIndex,
        windowId: stableWindowId,
      );
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TmuxAlertNotificationPayload &&
          hostId == other.hostId &&
          connectionId == other.connectionId &&
          tmuxSessionName == other.tmuxSessionName &&
          windowIndex == other.windowIndex &&
          windowId == other.windowId;

  @override
  int get hashCode =>
      Object.hash(hostId, connectionId, tmuxSessionName, windowIndex, windowId);
}

/// Builds the terminal route location for a tmux alert notification tap.
String buildTmuxAlertTerminalLocation(TmuxAlertNotificationPayload payload) =>
    Uri(
      path: '/terminal/${payload.hostId}',
      queryParameters: <String, String>{
        'connectionId': '${payload.connectionId}',
        'tmuxSession': payload.tmuxSessionName,
        'tmuxWindow': '${payload.windowIndex}',
        if (payload.windowId != null) 'tmuxWindowId': payload.windowId!,
      },
    ).toString();

/// Payload attached to a terminal desktop notification (OSC 9 / 777 / 99).
@immutable
class TerminalNotificationPayload {
  /// Creates a new [TerminalNotificationPayload].
  const TerminalNotificationPayload({
    required this.hostId,
    required this.connectionId,
    this.platformNotificationId,
    this.notificationIdentifier,
    this.reportsActivation = false,
    this.focusOnActivation = true,
    this.tmuxSessionName,
    this.tmuxWindowIndex,
    this.tmuxWindowId,
  });

  static const _type = 'terminal-notification';
  static const _version = 4;

  /// Host that owns the connection that emitted the notification.
  final int hostId;

  /// Existing SSH connection that emitted the notification.
  final int connectionId;

  /// Exact local notification ID used for expiration and replacement.
  final int? platformNotificationId;

  /// Kitty identifier to echo when activation reporting was requested.
  final String? notificationIdentifier;

  /// Whether tapping this notification sends an OSC 99 activation report.
  final bool reportsActivation;

  /// Whether tapping should navigate to the originating terminal.
  final bool focusOnActivation;

  /// Multiplexer session that owned the foreground window when the
  /// notification was emitted, when known.
  ///
  /// Opaque routing identifier only, matching the tmux alert payload: never
  /// a window name, title, command, or path.
  final String? tmuxSessionName;

  /// Index of the foreground window inside [tmuxSessionName], when known.
  final int? tmuxWindowIndex;

  /// Stable ID (for example `@7`) of the foreground window, when reported.
  final String? tmuxWindowId;

  /// Encodes this payload for the notification plugin.
  String encode() => jsonEncode(<String, Object>{
    'type': _type,
    'version': _version,
    'hostId': hostId,
    'connectionId': connectionId,
    'platformNotificationId': ?platformNotificationId,
    'notificationIdentifier': ?notificationIdentifier,
    'reportsActivation': reportsActivation,
    'focusOnActivation': focusOnActivation,
    'tmuxSessionName': ?tmuxSessionName,
    'tmuxWindowIndex': ?tmuxWindowIndex,
    'tmuxWindowId': ?tmuxWindowId,
  });

  /// Decodes current payloads and navigation-only version 1 payloads.
  static TerminalNotificationPayload? decode(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, Object?> || decoded['type'] != _type) {
        return null;
      }
      final version = decoded['version'];
      if (version != 1 && version != 2 && version != 3 && version != _version) {
        return null;
      }
      final hostId = decoded['hostId'];
      final connectionId = decoded['connectionId'];
      final platformNotificationId = decoded['platformNotificationId'];
      final identifier = decoded['notificationIdentifier'];
      final reportsActivation = decoded['reportsActivation'];
      final focusOnActivation = decoded['focusOnActivation'];
      final tmuxSessionName = decoded['tmuxSessionName'];
      final tmuxWindowIndex = decoded['tmuxWindowIndex'];
      final tmuxWindowId = decoded['tmuxWindowId'];
      if (hostId is! int ||
          connectionId is! int ||
          (platformNotificationId != null && platformNotificationId is! int) ||
          (identifier != null && identifier is! String) ||
          (reportsActivation != null && reportsActivation is! bool) ||
          (focusOnActivation != null && focusOnActivation is! bool)) {
        return null;
      }
      // The window fields are optional routing context, so wrong-typed or
      // malformed values sanitize to absent (session-level navigation)
      // instead of dropping the notification tap the way a required-field
      // mismatch would.
      final sessionName = tmuxSessionName is String ? tmuxSessionName : null;
      final windowIndex = tmuxWindowIndex is int ? tmuxWindowIndex : null;
      final windowId = tmuxWindowId is String ? tmuxWindowId : null;
      return TerminalNotificationPayload(
        hostId: hostId,
        connectionId: connectionId,
        platformNotificationId: platformNotificationId as int?,
        notificationIdentifier: identifier as String?,
        reportsActivation: reportsActivation as bool? ?? false,
        focusOnActivation: focusOnActivation as bool? ?? true,
        tmuxSessionName: sessionName != null && sessionName.trim().isNotEmpty
            ? sessionName
            : null,
        tmuxWindowIndex: windowIndex != null && windowIndex >= 0
            ? windowIndex
            : null,
        tmuxWindowId: windowId != null && isValidTmuxWindowId(windowId)
            ? windowId
            : null,
      );
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TerminalNotificationPayload &&
          hostId == other.hostId &&
          connectionId == other.connectionId &&
          platformNotificationId == other.platformNotificationId &&
          notificationIdentifier == other.notificationIdentifier &&
          reportsActivation == other.reportsActivation &&
          focusOnActivation == other.focusOnActivation &&
          tmuxSessionName == other.tmuxSessionName &&
          tmuxWindowIndex == other.tmuxWindowIndex &&
          tmuxWindowId == other.tmuxWindowId;

  @override
  int get hashCode => Object.hash(
    hostId,
    connectionId,
    platformNotificationId,
    notificationIdentifier,
    reportsActivation,
    focusOnActivation,
    tmuxSessionName,
    tmuxWindowIndex,
    tmuxWindowId,
  );
}

/// Builds a local notification identifier scoped to one SSH connection.
///
/// Kitty's protocol identifier makes create/update/close actions address the
/// same local notification without exposing that user-controlled string.
int buildTerminalNotificationId(int connectionId, {String? identifier}) =>
    Object.hash('terminal-notification', connectionId, identifier) & 0x3fffffff;

/// The channels pushes are posted on (see `showPushNotificationFromData`).
const _pushChannelIds = {
  pushAgentAttentionChannelId,
  pushAgentUpdatesChannelId,
};

/// Whether [notification] was posted for a push (by its channel, or by its
/// tap payload on Android before 8, which has no channels) rather than raised
/// by the app itself.
bool isPushNotification(ActiveNotification notification) =>
    _pushChannelIds.contains(notification.channelId) ||
    decodePushTapPayload(notification.payload) != null;

/// Of [slots], the ones holding a notification the app raised itself, which
/// a push may clear; a push in one stays (see `PushNotificationPost`).
List<ActiveNotification> localNotificationSlots(
  Iterable<ActiveNotification> active,
  Iterable<int> slots,
) => [
  for (final notification in active)
    if (slots.contains(notification.id) && !isPushNotification(notification))
      notification,
];

// The Android plugin lists tags but omits tap payloads. Only the random
// reference is visible to listeners. Both engines can recover the route
// from device storage, never the question, response or authority to answer.
const _routeStore = FlutterSecureStorage();
const _routeKey = 'monkeyssh_acp_delivered_v1';
final _androidPosts = SerialTaskQueue();
final _requestTag = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

Future<Map<String, String>> _requestRoutes() async {
  final stored = await _routeStore.read(key: _routeKey);
  if (stored == null) return {};
  final routes = jsonDecode(stored) as Map<String, Object?>;
  return routes.cast<String, String>();
}

/// Recovers only verified routes for the exact currently visible (id, tag).
/// Never consult this index to select or authorize a response.
Future<List<ActiveNotification>> activeNotificationsWithRoutes(
  FlutterLocalNotificationsPlugin plugin,
) async {
  final active = await plugin.getActiveNotifications();
  if (defaultTargetPlatform != TargetPlatform.android ||
      !active.any((a) => a.tag != null && a.payload == null)) {
    return active;
  }
  try {
    final routes = await _requestRoutes();
    return active.map((item) {
      final tag = item.tag;
      if (tag == null || item.payload != null || isPushNotification(item)) {
        return item;
      }
      final route = AcpNotificationPayload.decode(routes[tag]);
      if (route == null ||
          route.requestRef != tag ||
          acpNotificationIdFor(route) != item.id) {
        return item;
      }
      return ActiveNotification(
        id: item.id,
        tag: tag,
        channelId: item.channelId,
        payload: route.encode(),
      );
    }).toList();
  } on Object {
    return active;
  }
}

// Only the app engine adds requests. Serialize posts and prune dismissed
// entries on the next post. Capture superseded tags BEFORE posting so cleanup
// of an older alert can never cancel a newer one, even after process death.
Future<List<String>> _rememberAndroidRequest(
  FlutterLocalNotificationsPlugin plugin,
  int id,
  String payload,
) async {
  final route = AcpNotificationPayload.decode(payload);
  final tag = route?.requestRef;
  if (route == null || tag == null || acpNotificationIdFor(route) != id) {
    return [];
  }
  final superseded = <String>[];
  try {
    final active = await plugin.getActiveNotifications();
    final visible = <String>{};
    for (final item in active) {
      final previous = item.tag;
      if (previous == null ||
          !_requestTag.hasMatch(previous) ||
          item.channelId != null &&
              item.channelId != acpNotificationChannelId) {
        continue;
      }
      visible.add(previous);
      if (item.id == id && previous != tag) superseded.add(previous);
    }
    final routes = await _requestRoutes();
    routes.removeWhere((key, _) => !visible.contains(key));
    routes[tag] = route.encode();
    await _routeStore.write(key: _routeKey, value: jsonEncode(routes));
  } on Object {
    // Failure to index a private alert cannot authorize a cleanup by id.
  }
  return superseded;
}

/// A notification slot for one multiplexer window. A window has two, as its
/// pushes do (see MonkeyMux's collapse key): one for a request its program
/// waits on ([request], an approval or a question) and one for everything
/// else, so a routine event never replaces a request. Its bell alerts, the
/// program notifications its server forwards and (on Android) its pushes
/// share them, so a window shows one notification per slot however many
/// events or connections raise them; a bell while the program waits goes to
/// the request slot. [windowKey] is the window's stable id (such as `@3`),
/// else `index:<n>`. Stable across runs and isolates (FNV-1a), so a newer
/// event replaces one an earlier run posted; namespaced away from agent chat
/// ids.
int buildWindowNotificationId(
  int hostId,
  String tmuxSessionName,
  String windowKey, {
  bool request = false,
}) {
  final value =
      'window|$hostId|$tmuxSessionName|$windowKey${request ? '|request' : ''}';
  var hash = 0x811c9dc5;
  for (final unit in utf8.encode(value)) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return 0x20000000 | (hash & 0x1fffffff);
}

/// Who posted the notification showing in each window slot (see
/// [buildWindowNotificationId]), so only that poster clears it. A window's
/// slot is shared by its bells and program notifications on every connection
/// to the session, and a poster whose notification was replaced must not
/// clear the one that replaced it.
class WindowNotificationSlots {
  final _owners = <int, Object>{};
  final _kept = <int>{};

  /// Records [owner] as the poster of the notification in slot [id].
  void claim(int id, Object owner) => _owners[id] = owner;

  /// Forgets slot [id] if [owner] still owns it, and returns whether it did.
  bool release(int id, Object owner) {
    if (!identical(_owners[id], owner)) return false;
    _owners.remove(id);
    return true;
  }

  /// Releases slot [id] from [owner] but remembers it: a window bar closing
  /// leaves a notification in a request slot (it may stand in for the
  /// request's push), for a later bar to clear once the request is resolved
  /// (see [takeKept]).
  void keep(int id, Object owner) {
    if (release(id, owner)) _kept.add(id);
  }

  /// Forgets kept slot [id] and returns whether it was kept.
  bool takeKept(int id) => _kept.remove(id);

  /// Forgets every slot.
  @visibleForTesting
  void clear() {
    _owners.clear();
    _kept.clear();
  }
}

/// A notification in the system's list, as
/// [LocalNotificationService.deliveredNotifications] found it.
@immutable
class DeliveredNotification {
  const DeliveredNotification._({
    int? id,
    String? tag,
    String? remoteId,
    this.previewGroup,
    this.payload,
    this.pushPayload,
  }) : _id = id,
       _tag = tag,
       _remoteId = remoteId;

  /// A notification the app posted, for tests.
  @visibleForTesting
  const DeliveredNotification.local(
    int id, {
    this.payload,
    this.pushPayload,
    this.previewGroup,
  }) : _id = id,
       _tag = null,
       _remoteId = null;

  /// A push iOS showed, for tests.
  @visibleForTesting
  const DeliveredNotification.remote(String id, String this.pushPayload)
    : _id = null,
      _tag = null,
      _remoteId = id,
      previewGroup = null,
      payload = null;

  final int? _id;
  final String? _tag;
  final String? _remoteId;

  /// Android can identify an exposed preview without returning the payload.
  final String? previewGroup;

  /// Whether [active] is this notification and not one that replaced it.
  bool _isStill(ActiveNotification active) =>
      active.id == _id &&
      active.tag == _tag &&
      (previewGroup != null
          ? active.groupKey == previewGroup
          : payload != null
          ? active.payload == payload
          : pushPayload != null &&
                decodePushTapPayload(active.payload) == pushPayload);

  /// The tap payload of a notification the app raised itself (a
  /// [TmuxAlertNotificationPayload], [TerminalNotificationPayload] or
  /// [AcpNotificationPayload]); null for a push.
  final String? payload;

  /// The encrypted payload of a push; null for anything else.
  final String? pushPayload;
}

/// The app-wide owners of window notification slots.
final windowNotificationSlots = WindowNotificationSlots();

/// Builds the terminal route location for a terminal notification tap.
///
/// Carries the emitting multiplexer window when the payload captured one so
/// the tap focuses that window instead of whichever window is active later.
/// Without window context the tap falls back to session-level navigation.
String buildTerminalNotificationLocation(TerminalNotificationPayload payload) {
  final tmuxSessionName = payload.tmuxSessionName?.trim();
  final tmuxWindowIndex = payload.tmuxWindowIndex;
  final tmuxWindowId = payload.tmuxWindowId;
  final hasWindowTarget =
      tmuxSessionName != null &&
      tmuxSessionName.isNotEmpty &&
      tmuxWindowIndex != null &&
      tmuxWindowIndex >= 0;
  return Uri(
    path: '/terminal/${payload.hostId}',
    queryParameters: <String, String>{
      'connectionId': '${payload.connectionId}',
      if (hasWindowTarget) 'tmuxSession': tmuxSessionName,
      if (hasWindowTarget) 'tmuxWindow': '$tmuxWindowIndex',
      if (hasWindowTarget &&
          tmuxWindowId != null &&
          isValidTmuxWindowId(tmuxWindowId))
        'tmuxWindowId': tmuxWindowId,
    },
  ).toString();
}

/// Coarse category of an ACP notification. Never carries prompt, tool, path,
/// or content details.
enum AcpNotificationKind {
  /// A prompt turn finished while the app was backgrounded.
  completion,

  /// The agent requested a permission decision while the app was
  /// backgrounded.
  permission,

  /// The agent requested approval for a validated file write.
  writeApproval,

  /// The agent asked for information or to open a page (an elicitation).
  input,
}

/// Stable, process-independent notification ID namespaced away from terminal
/// notifications. The same session/kind intentionally replaces itself while
/// different sessions and approval kinds remain separately actionable.
int acpNotificationIdFor(AcpNotificationPayload payload) {
  final value =
      '${payload.kind.name}|${payload.hostId}|${payload.providerId}|'
      '${payload.bridgeId}|${payload.acpSessionId}';
  var hash = 0x811c9dc5;
  for (final codeUnit in value.codeUnits) {
    hash ^= codeUnit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return 0x40000000 | (hash & 0x3fffffff);
}

/// Payload attached to an ACP agent notification.
///
/// Deliberately holds only stable identifiers: no prompt text, tool output,
/// paths, commands, or session titles are ever included.
@immutable
class AcpNotificationPayload {
  /// Creates a new [AcpNotificationPayload].
  const AcpNotificationPayload({
    required this.kind,
    required this.hostId,
    required this.providerId,
    required this.bridgeId,
    required this.acpSessionId,
    this.requestRef,
    this.requestSequence,
    this.tmuxSessionName,
    this.tmuxWindowId,
  });

  static const _type = 'acp-notification';
  static const _version = 1;

  /// Notification category.
  final AcpNotificationKind kind;

  /// Random, process-local reference to a pending decision. Neither a wire
  /// request id nor an option, and never sufficient to authorize a response.
  final String? requestRef;

  /// Original bridge event for review after app restart, never an answer.
  final int? requestSequence;

  /// Host that owns the ACP session.
  final int hostId;

  /// ACP provider identifier (built-in or custom), never a raw command.
  final String providerId;

  /// Remote MonkeyMux ACP bridge identifier.
  final String bridgeId;

  /// Remote ACP session identifier.
  final String acpSessionId;

  /// MonkeyMux session owning the native agent window, when known.
  final String? tmuxSessionName;

  /// Stable MonkeyMux window ID (such as `@3`) owning the native agent
  /// bridge, when known.
  final String? tmuxWindowId;

  /// Encodes this payload for the notification plugin.
  String encode() => jsonEncode(<String, Object>{
    'type': _type,
    'version': _version,
    'kind': kind.name,
    'requestRef': ?requestRef,
    'requestSequence': ?requestSequence,
    'hostId': hostId,
    'providerId': providerId,
    'bridgeId': bridgeId,
    'acpSessionId': acpSessionId,
    'tmuxSessionName': ?tmuxSessionName,
    'tmuxWindowId': ?tmuxWindowId,
  });

  /// Decodes a notification payload, returning `null` for other payload types.
  static AcpNotificationPayload? decode(String? payload) {
    if (payload == null || payload.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, Object?> ||
          decoded['type'] != _type ||
          decoded['version'] != _version) {
        return null;
      }
      final kindName = decoded['kind'];
      final hostId = decoded['hostId'];
      final providerId = decoded['providerId'];
      final bridgeId = decoded['bridgeId'];
      final acpSessionId = decoded['acpSessionId'];
      AcpNotificationKind? kind;
      for (final value in AcpNotificationKind.values) {
        if (value.name == kindName) {
          kind = value;
          break;
        }
      }
      if (kind == null ||
          hostId is! int ||
          providerId is! String ||
          providerId.isEmpty ||
          bridgeId is! String ||
          bridgeId.isEmpty ||
          acpSessionId is! String ||
          acpSessionId.isEmpty) {
        return null;
      }
      final rawSessionName = decoded['tmuxSessionName'];
      final tmuxSessionName =
          rawSessionName is String && rawSessionName.trim().isNotEmpty
          ? rawSessionName
          : null;
      final rawWindowId = decoded['tmuxWindowId'];
      final tmuxWindowId =
          rawWindowId is String && isValidTmuxWindowId(rawWindowId)
          ? rawWindowId
          : null;
      final requestRef = decoded['requestRef'];
      return AcpNotificationPayload(
        kind: kind,
        requestSequence: switch (decoded['requestSequence']) {
          final int value when value > 0 => value,
          _ => null,
        },
        requestRef: requestRef is String && _requestTag.hasMatch(requestRef)
            ? requestRef
            : null,
        hostId: hostId,
        providerId: providerId,
        bridgeId: bridgeId,
        acpSessionId: acpSessionId,
        tmuxSessionName: tmuxSessionName,
        tmuxWindowId: tmuxWindowId,
      );
    } on FormatException {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpNotificationPayload &&
          kind == other.kind &&
          requestRef == other.requestRef &&
          requestSequence == other.requestSequence &&
          hostId == other.hostId &&
          providerId == other.providerId &&
          bridgeId == other.bridgeId &&
          acpSessionId == other.acpSessionId &&
          tmuxSessionName == other.tmuxSessionName &&
          tmuxWindowId == other.tmuxWindowId;

  @override
  int get hashCode => Object.hash(
    kind,
    requestRef,
    requestSequence,
    hostId,
    providerId,
    bridgeId,
    acpSessionId,
    tmuxSessionName,
    tmuxWindowId,
  );
}

/// Route path for the full-screen ACP agent chat.
const acpAgentChatRoutePath = '/agents/chat';

/// Query key carrying the opaque host identifier for the agent chat route.
const acpAgentChatHostQueryKey = 'h';

/// Query key carrying the opaque provider identifier for the agent chat route.
const acpAgentChatProviderQueryKey = 'p';

/// Query key carrying the opaque bridge identifier for the agent chat route.
const acpAgentChatBridgeQueryKey = 'b';

/// Query key carrying the opaque remote ACP session identifier for the agent
/// chat route.
const acpAgentChatSessionQueryKey = 's';

/// Query key for a process-local card reference. Used only for scrolling.
const acpNotificationRequestQueryKey = 'acpRequest';

/// Original event for matching an exact request on reopen.
const acpReviewSequenceKey = 'acpReviewSequence';

/// Query key carrying the SHA-256 reference of the originating ACP session
/// from a push notification tap.
const acpAgentChatSessionRefQueryKey = 'sr';

/// Safe fallback used when an ACP chat has no route beneath it.
///
/// Native ACP sessions live in the MonkeyMux window navigator, so the fallback
/// returns to active connections rather than a separate top-level workspace.
String buildAcpSessionFallbackLocation() =>
    Uri(path: '/', queryParameters: const {'tab': 'connections'}).toString();

/// Builds the deep-link location for a specific native ACP chat session inside
/// its owning terminal and MonkeyMux workspace, carrying only opaque
/// identifiers. No working directory, title, command, prompt, or path is ever
/// placed in the URL.
String buildAgentChatLocation({
  required int hostId,
  required String providerId,
  required String bridgeId,
  required String acpSessionId,
  String? requestRef,
  int? requestSequence,
  int? connectionId,
  String? tmuxSessionName,
  int? tmuxWindowIndex,
  String? tmuxWindowId,
}) {
  final sessionName = tmuxSessionName?.trim();
  final windowId = tmuxWindowId?.trim();
  return Uri(
    path: '/terminal/$hostId',
    queryParameters: <String, String>{
      if (connectionId != null) 'connectionId': '$connectionId',
      if (sessionName != null && sessionName.isNotEmpty) ...<String, String>{
        'tmuxSession': sessionName,
        if (windowId != null &&
            isValidTmuxWindowId(windowId)) ...<String, String>{
          'tmuxWindow': '${tmuxWindowIndex ?? 0}',
          'tmuxWindowId': windowId,
        } else if (tmuxWindowIndex != null)
          'tmuxWindow': '$tmuxWindowIndex',
      },
      acpAgentChatProviderQueryKey: providerId,
      acpAgentChatBridgeQueryKey: bridgeId,
      acpAgentChatSessionQueryKey: acpSessionId,
      acpNotificationRequestQueryKey: ?requestRef,
      if (requestSequence != null) ...{
        acpReviewSequenceKey: '$requestSequence',
        acpAgentChatHostQueryKey: '$hostId',
      },
    },
  ).toString();
}

/// Builds the safe navigation location for an ACP notification tap.
///
/// The native session is selected inside its owning terminal, preserving the
/// window and connection controls.
String buildAcpNotificationLocation(AcpNotificationPayload payload) =>
    buildAgentChatLocation(
      hostId: payload.hostId,
      providerId: payload.providerId,
      bridgeId: payload.bridgeId,
      acpSessionId: payload.acpSessionId,
      requestRef: payload.requestRef,
      requestSequence: payload.requestSequence,
      tmuxSessionName: payload.tmuxSessionName,
      tmuxWindowId: payload.tmuxWindowId,
    );

/// Service for showing local notifications inside the app.
class LocalNotificationService {
  /// Creates a new [LocalNotificationService].
  LocalNotificationService({
    FlutterLocalNotificationsPlugin? plugin,
    AppPermissionService permissions = const AppPermissionService(),
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
       _permissions = permissions;

  static const _tmuxAlertNotificationChannel = AndroidNotificationChannel(
    tmuxAlertNotificationChannelId,
    'tmux alerts',
    description: 'Window activity alerts for tmux sessions.',
    importance: Importance.high,
  );

  static const _terminalNotificationChannels = <AndroidNotificationChannel>[
    AndroidNotificationChannel(
      terminalNotificationLowChannelId,
      'Quiet terminal notifications',
      description: 'Low-priority notifications sent by the remote shell.',
      importance: Importance.low,
    ),
    AndroidNotificationChannel(
      terminalNotificationChannelId,
      'Terminal notifications',
      description: 'Notifications sent by the remote shell.',
    ),
    AndroidNotificationChannel(
      terminalNotificationCriticalChannelId,
      'Critical terminal notifications',
      description: 'Critical notifications sent by the remote shell.',
      importance: Importance.max,
    ),
    AndroidNotificationChannel(
      terminalNotificationLowSilentChannelId,
      'Silent quiet terminal notifications',
      description:
          'Silent low-priority notifications sent by the remote shell.',
      importance: Importance.low,
      playSound: false,
    ),
    AndroidNotificationChannel(
      terminalNotificationSilentChannelId,
      'Silent terminal notifications',
      description: 'Silent notifications sent by the remote shell.',
      playSound: false,
    ),
    AndroidNotificationChannel(
      terminalNotificationCriticalSilentChannelId,
      'Silent critical terminal notifications',
      description: 'Silent critical notifications sent by the remote shell.',
      importance: Importance.max,
      playSound: false,
    ),
  ];

  /// Android terminal channels exposed for focused channel-policy tests.
  @visibleForTesting
  static List<AndroidNotificationChannel>
  get debugTerminalNotificationChannels => _terminalNotificationChannels;

  static const _acpNotificationChannel = AndroidNotificationChannel(
    acpNotificationChannelId,
    'Agent notifications',
    description:
        'Agent completion and permission alerts shown only while the app '
        'is in the background.',
    importance: Importance.high,
  );

  static const _actionsChannel = MethodChannel(
    'xyz.depollsoft.monkeyssh/acp_notification_actions',
  );

  // Keep only opaque references, including for Open taps pending app unlock.
  final _resolvedRequests = <String>{};

  /// Whether the live registry confirmed this request was answered or withdrawn.
  bool isAcpRequestResolved(AcpNotificationPayload payload) =>
      _resolvedRequests.contains(payload.requestRef);

  /// A peer or the user resolved this precise request.
  Future<void> retireAcpRequest(AcpNotificationPayload payload) async {
    final reference = payload.requestRef;
    if (reference == null || !_resolvedRequests.add(reference)) return;
    if (_resolvedRequests.length > 128) {
      _resolvedRequests.remove(_resolvedRequests.first);
    }
    await _updateAcpRequest(payload);
  }

  /// Remove live controls after a lock or detach, retaining Open.
  Future<void> requireAcpReview(AcpNotificationPayload payload) =>
      _updateAcpRequest(payload, review: true);

  // A new request or push may own the slot. Recheck the opaque reference
  // before changing the delivered notification. Never prompt for permission.
  Future<void> _updateAcpRequest(
    AcpNotificationPayload payload, {
    bool review = false,
  }) {
    final id = acpNotificationIdFor(payload);
    return _enqueueNotification(id, () async {
      if (review && isAcpRequestResolved(payload)) return;
      try {
        if (defaultTargetPlatform == TargetPlatform.android) {
          try {
            if (await _actionsChannel.invokeMethod<bool>(
                  review ? 'review' : 'remove',
                  {'id': id, 'reference': payload.requestRef},
                ) ==
                true) {
              return;
            }
          } on MissingPluginException {
            // Legacy plugin notification on an older engine.
          }
        }
        if (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.macOS) {
          final active = await _plugin.getActiveNotifications();
          final current = active
              .where(
                (item) =>
                    item.id == id &&
                    (item.payload == payload.encode() ||
                        (defaultTargetPlatform == TargetPlatform.android &&
                            payload.requestRef != null &&
                            item.tag == payload.requestRef)),
              )
              .firstOrNull;
          if (current == null) return;
          if (review && defaultTargetPlatform != TargetPlatform.iOS) return;
          if (review) {
            await _plugin.show(
              id: id,
              title: current.title,
              body: 'Open the app to review and respond.',
              payload: payload.encode(),
              notificationDetails: _alertDetails(
                _acpNotificationChannel,
                buttons: AcpNotificationButtons.review,
              ),
            );
          } else {
            await _plugin.cancel(id: id, tag: current.tag);
          }
        }
      } on MissingPluginException {
        // The stale reference is still blocked at tap time.
      } on PlatformException {
        // Listing and removal are best effort.
      }
    });
  }

  // A cached engine can see a prior activity intent again, even after
  // another notification was opened. Never replay a consumed request tap.
  final _openedRequests = <String>{};

  bool _takeAcpTap(AcpNotificationPayload payload) {
    final reference = payload.requestRef;
    if (reference == null) return true;
    if (!_openedRequests.add(reference)) {
      return false;
    }
    if (_openedRequests.length > 128) {
      _openedRequests.remove(_openedRequests.first);
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      // An explicit Open action doesn't get the body tap's auto-cancel.
      unawaited(_updateAcpRequest(payload));
    }
    return true;
  }

  void _openAcpRequest(AcpNotificationPayload payload) {
    if (!_acpNotificationTapController.isClosed && _takeAcpTap(payload)) {
      _acpNotificationTapController.add(payload);
    }
  }

  /// Registered by the lifecycle coordinator that owns the live sessions.
  Future<bool> Function(AcpNotificationPayload, AcpNotificationAction, String?)?
  onAcpAction;

  /// Recheck at dispatch time, after asynchronous settings lookups.
  Future<bool> isDeviceUnlocked(String reference) async =>
      await _actionsChannel.invokeMethod<bool>('isDeviceUnlocked', reference) ==
      true;

  // Only the private Android receiver can deliver answers. MainActivity is
  // exported, so plugin intents reaching it can *only* navigate.
  Future<bool> _androidAction(MethodCall call) async {
    if (call.method != 'answer' ||
        defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    if (call.arguments case {
      'payload': final String encoded,
      'id': final int id,
      'action': final String action,
      'input': final String? input,
    }) {
      final payload = AcpNotificationPayload.decode(encoded);
      if (payload != null &&
          payload.requestRef != null &&
          id == acpNotificationIdFor(payload)) {
        if (_openedRequests.contains(payload.requestRef)) return true;
        return await onAcpAction?.call(
              payload,
              AcpNotificationAction.fromId(action),
              input,
            ) ==
            true;
      }
    }
    return false;
  }

  final FlutterLocalNotificationsPlugin _plugin;
  final AppPermissionService _permissions;
  final StreamController<TmuxAlertNotificationPayload> _tmuxAlertTapController =
      StreamController<TmuxAlertNotificationPayload>.broadcast();
  final StreamController<TerminalNotificationPayload>
  _terminalNotificationTapController =
      StreamController<TerminalNotificationPayload>.broadcast();
  final StreamController<AcpNotificationPayload> _acpNotificationTapController =
      StreamController<AcpNotificationPayload>.broadcast();
  final StreamController<String> _pushNotificationTapController =
      StreamController<String>.broadcast();
  Future<bool>? _initializeFuture;
  TmuxAlertNotificationPayload? _launchTmuxAlert;
  TerminalNotificationPayload? _launchTerminalNotification;
  AcpNotificationPayload? _launchAcpNotification;
  String? _launchPushPayload;
  bool _didConsumeLaunchPushPayload = false;
  bool _didConsumeLaunchTmuxAlert = false;
  bool _didConsumeLaunchTerminalNotification = false;
  bool _didConsumeLaunchAcpNotification = false;

  /// Emits whenever the user taps a tmux alert notification.
  Stream<TmuxAlertNotificationPayload> get tmuxAlertTaps =>
      _tmuxAlertTapController.stream;

  /// Emits whenever the user taps a terminal desktop notification.
  Stream<TerminalNotificationPayload> get terminalNotificationTaps =>
      _terminalNotificationTapController.stream;

  /// Emits whenever the user taps an ACP agent notification.
  Stream<AcpNotificationPayload> get acpNotificationTaps =>
      _acpNotificationTapController.stream;

  /// Emits the encrypted payload whenever the user taps a push notification
  /// the app posted itself (Android shows data-only pushes locally).
  Stream<String> get pushNotificationTaps =>
      _pushNotificationTapController.stream;

  /// Returns the encrypted payload of the push notification that launched the
  /// app, if one has not been consumed.
  Future<String?> consumeLaunchPushPayload() async {
    final didInitialize = await initialize();
    if (!didInitialize || _didConsumeLaunchPushPayload) return null;
    _didConsumeLaunchPushPayload = true;
    return _launchPushPayload;
  }

  /// The encrypted payload of the push notification whose tap started the
  /// current Android activity. MainActivity keeps its engine, so when the
  /// activity was destroyed while the process lived on (swiped from Recents
  /// during a session), a tap starts a new activity on the running engine;
  /// the plugin hands that tap over only through the activity's intent,
  /// which [consumeLaunchPushPayload] read once at startup. Callers drop a
  /// payload they already opened.
  Future<String?> currentActivityPushPayload() async {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    if (!await initialize()) return null;
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (!(details?.didNotificationLaunchApp ?? false)) return null;
    return decodePushTapPayload(details?.notificationResponse?.payload);
  }

  /// A new Android activity can start on the still-running SSH engine. In
  /// that case there is no onNewIntent callback and the launch payload has
  /// already been consumed. Read just the destination, never an answer.
  Future<void> checkForAcpActivityTap() async {
    if (defaultTargetPlatform != TargetPlatform.android ||
        _initializeFuture == null ||
        !await initialize()) {
      return;
    }
    try {
      final launch = await _plugin.getNotificationAppLaunchDetails();
      if (launch?.didNotificationLaunchApp != true) return;
      final payload = AcpNotificationPayload.decode(
        launch?.notificationResponse?.payload,
      );
      if (payload == null ||
          payload.requestRef == null ||
          _acpNotificationTapController.isClosed) {
        return;
      }
      _openAcpRequest(payload);
    } on MissingPluginException {
      // No activity attached.
    } on PlatformException {
      // An activity disappearing during resume has no tap to route here.
    }
  }

  /// Ensures the underlying notification plugin is initialized.
  Future<bool> initialize() => _initializeFuture ??= _initializeInternal();

  /// Releases notification routing resources.
  void dispose() {
    if (defaultTargetPlatform == TargetPlatform.android &&
        _initializeFuture != null) {
      _actionsChannel.setMethodCallHandler(null);
    }
    unawaited(_tmuxAlertTapController.close());
    unawaited(_terminalNotificationTapController.close());
    unawaited(_acpNotificationTapController.close());
    unawaited(_pushNotificationTapController.close());
  }

  /// Returns the tmux alert that launched the app, if one has not been consumed.
  Future<TmuxAlertNotificationPayload?> consumeLaunchTmuxAlert() async {
    final didInitialize = await initialize();
    if (!didInitialize || _didConsumeLaunchTmuxAlert) {
      return null;
    }
    _didConsumeLaunchTmuxAlert = true;
    return _launchTmuxAlert;
  }

  /// Returns the terminal notification that launched the app, if one has not
  /// been consumed.
  Future<TerminalNotificationPayload?>
  consumeLaunchTerminalNotification() async {
    final didInitialize = await initialize();
    if (!didInitialize || _didConsumeLaunchTerminalNotification) {
      return null;
    }
    _didConsumeLaunchTerminalNotification = true;
    return _launchTerminalNotification;
  }

  /// Returns the ACP notification that launched the app, if one has not been
  /// consumed.
  Future<AcpNotificationPayload?> consumeLaunchAcpNotification() async {
    final didInitialize = await initialize();
    if (!didInitialize || _didConsumeLaunchAcpNotification) {
      return null;
    }
    _didConsumeLaunchAcpNotification = true;
    final launch = _launchAcpNotification;
    return launch != null && _takeAcpTap(launch) ? launch : null;
  }

  /// Shows or refreshes a tmux alert notification.
  ///
  /// Server-forwarded background notifications reuse this routing with
  /// their own title, body, and Kitty presentation (urgency, sound,
  /// timeout); plain bell/activity alerts omit those and keep alert
  /// styling. [subtitle] carries the host, session, and window context the
  /// tap navigates to; see [buildNotificationSubtitle].
  Future<void> showTmuxAlert({
    required int notificationId,
    required String title,
    required String body,
    required TmuxAlertNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency? urgency,
    TerminalNotificationSound? sound,
    Duration? timeout,
  }) {
    final details = urgency == null && sound == null && timeout == null
        ? _alertDetails(_tmuxAlertNotificationChannel, subtitle: subtitle)
        : buildTerminalNotificationDetails(
            urgency: urgency ?? TerminalNotificationUrgency.normal,
            sound: sound ?? TerminalNotificationSound.silent,
            timeout: timeout,
            subtitle: subtitle,
          );
    return _showNotification(
      notificationId: notificationId,
      title: title,
      body: body,
      payload: payload.encode(),
      allowSound: sound == TerminalNotificationSound.system,
      details: details,
    );
  }

  /// Shows a terminal desktop notification emitted by the remote shell.
  ///
  /// [subtitle] carries the host and window context the tap navigates to;
  /// see [buildNotificationSubtitle]. Returns whether the notification was
  /// handed to the platform plugin.
  Future<bool> showTerminalNotification({
    required int notificationId,
    required String title,
    required String body,
    required TerminalNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency urgency = TerminalNotificationUrgency.normal,
    TerminalNotificationSound sound = TerminalNotificationSound.silent,
    Duration? timeout,
  }) => _showNotification(
    notificationId: notificationId,
    title: title,
    body: body,
    payload: payload.encode(),
    allowSound: sound == TerminalNotificationSound.system,
    details: buildTerminalNotificationDetails(
      urgency: urgency,
      sound: sound,
      timeout: timeout,
      subtitle: subtitle,
    ),
  );

  /// Clears a terminal desktop notification by its local identifier.
  Future<void> clearTerminalNotification(int notificationId) =>
      _clearNotification(notificationId);

  /// Clears what the app showed in a window's notification slot (see
  /// [buildWindowNotificationId]). On Android a push for the window lands in
  /// the same slot, and this leaves one there: a window bar calls it when the
  /// host says the window went active, which says nothing about whether the
  /// user has seen the push. [removeDeliveredNotifications] takes a push away
  /// once the window is on screen.
  Future<void> clearWindowNotification(int notificationId) =>
      _enqueueNotification(notificationId, () async {
        if (!await initialize()) return;
        try {
          if (defaultTargetPlatform == TargetPlatform.android) {
            final active = await _plugin.getActiveNotifications();
            if (active.any(
              (notification) =>
                  notification.id == notificationId &&
                  isPushNotification(notification),
            )) {
              return;
            }
          }
          await _plugin.cancel(id: notificationId);
        } on MissingPluginException {
          // Widget and unit tests don't register platform notification plugins.
        } on PlatformException {
          // Without the list a push may be in the slot; a stale bell is the
          // smaller harm than a removed approval.
        }
      });

  static const _deliveredPushChannel = MethodChannel(
    'xyz.depollsoft.monkeyssh/delivered_push_notifications',
  );

  /// The notifications now in the system's list that carry a payload: the
  /// app's own and, on Android and iOS, pushes. Empty when the platform
  /// cannot list them.
  Future<List<DeliveredNotification>> deliveredNotifications() async {
    final listsDelivered = switch (defaultTargetPlatform) {
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.macOS => true,
      _ => false,
    };
    if (!listsDelivered || !await initialize()) return const [];
    final delivered = <DeliveredNotification>[];
    try {
      for (final active in await activeNotificationsWithRoutes(_plugin)) {
        final id = active.id;
        final payload = active.payload;
        if (id == null) continue;
        if (defaultTargetPlatform == TargetPlatform.android &&
            isQuestionPreviewGroup(active.groupKey)) {
          delivered.add(
            DeliveredNotification._(
              id: id,
              tag: active.tag,
              previewGroup: active.groupKey,
              pushPayload: decodePushTapPayload(payload),
            ),
          );
          continue;
        }
        if (payload == null || payload.isEmpty) continue;
        final push = decodePushTapPayload(payload);
        delivered.add(
          DeliveredNotification._(
            id: id,
            tag: active.tag,
            payload: push == null ? payload : null,
            pushPayload: push,
          ),
        );
      }
      // iOS shows a push itself, under its collapse id, so the plugin cannot
      // name it.
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        final pushes = await _deliveredPushChannel.invokeListMethod<Object?>(
          'list',
        );
        for (final push in pushes ?? const <Object?>[]) {
          if (push case {'id': final String id, 'p': final String payload}
              when id.isNotEmpty && payload.isNotEmpty) {
            delivered.add(
              DeliveredNotification._(remoteId: id, pushPayload: payload),
            );
          }
        }
      }
    } on MissingPluginException {
      // Widget and unit tests don't register platform notification plugins.
    } on PlatformException {
      // What could not be listed stays.
    }
    return delivered;
  }

  /// Removes [notifications] from the system's list and returns the ones it
  /// removed: one replaced since it was listed stays. Only for what the user
  /// is looking at in the app: unlike [clearWindowNotification] this removes
  /// pushes too.
  Future<List<DeliveredNotification>> removeDeliveredNotifications(
    Iterable<DeliveredNotification> notifications,
  ) async {
    final remote = <String, DeliveredNotification>{};
    final removed = <DeliveredNotification>[];
    final removals = <Future<void>>[];
    for (final notification in notifications) {
      final id = notification._id;
      if (notification._remoteId case final String remoteId) {
        remote[remoteId] = notification;
      } else if (id != null) {
        removals.add(
          _enqueueNotification(id, () async {
            try {
              // A newer notification may have taken this id since the list
              // was read; that one is about something else.
              final active = await activeNotificationsWithRoutes(_plugin);
              if (!active.any(notification._isStill)) return;
              await _plugin.cancel(id: id, tag: notification._tag);
              removed.add(notification);
            } on MissingPluginException {
              // Widget and unit tests don't register notification plugins.
            } on PlatformException {
              // It stays until the user clears it.
            }
          }),
        );
      }
    }
    if (remote.isNotEmpty) {
      removals.add(() async {
        try {
          final ids = await _deliveredPushChannel.invokeListMethod<String>(
            'remove',
            {
              'pushes': [
                for (final MapEntry(:key, :value) in remote.entries)
                  {'id': key, 'p': value.pushPayload},
              ],
            },
          );
          removed.addAll([
            for (final id in ids ?? const <String>[]) ?remote[id],
          ]);
        } on MissingPluginException {
          // Widget and unit tests don't register the channel.
        } on PlatformException {
          // They stay until the user clears them.
        }
      }());
    }
    await Future.wait(removals);
    return removed;
  }

  final _notificationOperations = <int, Future<void>>{};

  /// Number of notification IDs with unfinished platform operations.
  @visibleForTesting
  int get pendingNotificationOperationCount => _notificationOperations.length;

  Future<T> _enqueueNotification<T>(
    int notificationId,
    Future<T> Function() operation,
  ) {
    final previous =
        _notificationOperations[notificationId] ?? Future<void>.value();
    late final Future<void> completed;
    final result = previous.then((_) async {
      try {
        return await operation();
      } finally {
        if (identical(_notificationOperations[notificationId], completed)) {
          unawaited(_notificationOperations.remove(notificationId));
        }
      }
    });
    // Keep failures visible to the caller without blocking later cancellation.
    completed = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    _notificationOperations[notificationId] = completed;
    return result;
  }

  Future<void> _clearNotification(int notificationId) =>
      _enqueueNotification(notificationId, () async {
        if (!await initialize()) return;
        try {
          await _plugin.cancel(id: notificationId);
        } on MissingPluginException {
          // Widget and unit tests don't register platform notification plugins.
        }
      });

  /// Shows an ACP agent notification (completion or permission-needed).
  ///
  /// Callers must only invoke this while the app is backgrounded and a
  /// network/SSH path to the host still exists. A push is navigation-only.
  /// [title], [subtitle], and [body] must never include prompt text, tool
  /// arguments or output, paths, or commands. [subtitle] carries the host
  /// and session context the tap navigates to; see
  /// [buildNotificationSubtitle].
  Future<bool> showAcpNotification({
    required int notificationId,
    required String title,
    required String body,
    required AcpNotificationPayload payload,
    String? preview,
    Future<bool> Function()? canPreview,
    String? subtitle,
    AcpNotificationButtons? buttons,
  }) {
    Future<bool> post() => _showNotification(
      notificationId: notificationId,
      title: title,
      body: body,
      payload: payload.encode(),
      acpButtons: buttons,
      preview: preview,
      canPreview: canPreview,
      details: _alertDetails(
        _acpNotificationChannel,
        subtitle: subtitle,
        buttons: buttons,
      ),
    );

    return defaultTargetPlatform == TargetPlatform.android && buttons != null
        ? _androidPosts.run(post)
        : post();
  }

  NotificationDetails _alertDetails(
    AndroidNotificationChannel channel, {
    String? requestTag,
    String? subtitle,
    AcpNotificationButtons? buttons,
  }) {
    final darwinDetails = DarwinNotificationDetails(
      categoryIdentifier: buttons?.category,
      presentAlert: true,
      presentBadge: false,
      presentSound: false,
      subtitle: subtitle,
    );
    return NotificationDetails(
      android: AndroidNotificationDetails(
        channel.id,
        channel.name,
        channelDescription: channel.description,
        importance: channel.importance,
        priority: Priority.high,
        icon: _androidNotificationIcon,
        onlyAlertOnce: true,
        tag: requestTag,
        subText: subtitle,
        actions: buttons == null
            ? null
            : const [
                AndroidNotificationAction(
                  'acp.open',
                  'Review request',
                  showsUserInterface: true,
                ),
              ],
      ),
      iOS: darwinDetails,
      macOS: darwinDetails,
    );
  }

  Future<bool> _showNotification({
    required int notificationId,
    required String title,
    required String body,
    required String payload,
    required NotificationDetails details,
    AcpNotificationButtons? acpButtons,
    String? preview,
    Future<bool> Function()? canPreview,
    bool allowSound = false,
  }) => _enqueueNotification(notificationId, () async {
    if (!await initialize()) return false;
    if (!await _requestNotificationPermission(allowSound: allowSound)) {
      return false;
    }
    final superseded =
        defaultTargetPlatform == TargetPlatform.android && acpButtons != null
        ? await _rememberAndroidRequest(_plugin, notificationId, payload)
        : const <String>[];
    Future<bool> posted() async {
      for (final tag in superseded) {
        try {
          await _plugin.cancel(id: notificationId, tag: tag);
        } on Object {
          // This notification was posted. Never retry with different controls.
        }
      }
      return true;
    }

    final display = preview != null && await canPreview?.call() == true
        ? preview
        : null;
    final safeButtons = display == null
        ? AcpNotificationButtons.review
        : acpButtons;
    // The plugin's background actions use a separate engine, reuse
    // PendingIntents and cannot require authentication. Use the shared
    // engine on Android 12+, otherwise keep the foreground Open button.
    if (defaultTargetPlatform == TargetPlatform.android && acpButtons != null) {
      try {
        if (await _actionsChannel.invokeMethod<bool>('show', {
              'id': notificationId,
              'title': title,
              'body': body,
              'question': ?display,
              'channel': acpNotificationChannelId,
              'payload': payload,
              'answers': {for (final a in safeButtons!.answers) a.id: a.label},
            }) ==
            true) {
          return await posted();
        }
      } on MissingPluginException {
        // Fall through to Open.
      } on PlatformException {
        // Fall through to Open.
      }
    }
    try {
      await _plugin.show(
        id: notificationId,
        title: title,
        body: defaultTargetPlatform == TargetPlatform.iOS
            ? display ?? body
            : body,
        notificationDetails: acpButtons == null
            ? details
            : _alertDetails(
                _acpNotificationChannel,
                requestTag: AcpNotificationPayload.decode(payload)?.requestRef,
                buttons: defaultTargetPlatform == TargetPlatform.iOS
                    ? safeButtons
                    : AcpNotificationButtons.review,
              ),
        payload: payload,
      );
      return await posted();
    } on MissingPluginException {
      // Widget and unit tests don't register platform notification plugins.
      return false;
    }
  });

  Future<bool> _initializeInternal() async {
    if (kIsWeb) return false;
    if (_disableNotificationsForStoreScreenshots) return false;

    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        _actionsChannel.setMethodCallHandler(_androidAction);
      }
      final initializationSettings = InitializationSettings(
        android: const AndroidInitializationSettings(_androidNotificationIcon),
        iOS: DarwinInitializationSettings(
          notificationCategories: AcpNotificationButtons.categories,
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
        macOS: const DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      );
      final launchDetails = await _plugin.getNotificationAppLaunchDetails();
      final launchPayload = (launchDetails?.didNotificationLaunchApp ?? false)
          ? launchDetails?.notificationResponse?.payload
          : null;
      _launchTmuxAlert = TmuxAlertNotificationPayload.decode(launchPayload);
      _launchTerminalNotification = TerminalNotificationPayload.decode(
        launchPayload,
      );
      _launchAcpNotification = AcpNotificationPayload.decode(launchPayload);
      _launchPushPayload = decodePushTapPayload(launchPayload);

      await _plugin.initialize(
        settings: initializationSettings,
        onDidReceiveNotificationResponse: _handleNotificationResponse,
      );

      final androidImplementation = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidImplementation?.createNotificationChannel(
        _tmuxAlertNotificationChannel,
      );
      for (final channel in _terminalNotificationChannels) {
        await androidImplementation?.createNotificationChannel(channel);
      }
      await androidImplementation?.createNotificationChannel(
        _acpNotificationChannel,
      );

      return true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> _requestNotificationPermission({bool allowSound = false}) async {
    try {
      // Android and iOS ask through the app's permissions channel, which push
      // shares, so one queue holds every Android prompt and a denial counts
      // the same wherever it came from. It asks for sound up front.
      if (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.android ||
              defaultTargetPlatform == TargetPlatform.iOS)) {
        final status = await _permissions.request(AppPermission.notifications);
        return status.isGranted;
      }

      final macOSImplementation = _plugin
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >();
      if (macOSImplementation != null) {
        return await macOSImplementation.requestPermissions(
              alert: true,
              sound: allowSound,
            ) ??
            false;
      }

      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (error) {
      // The permissions channel or the macOS plugin failed the request, so
      // permission is not granted yet.
      DiagnosticsLogService.instance.warning(
        'notifications',
        'permission_request_failed',
        fields: {'code': error.code},
      );
      return false;
    }
  }

  void _handleNotificationResponse(NotificationResponse response) {
    final pushPayload = decodePushTapPayload(response.payload);
    if (pushPayload != null) {
      _pushNotificationTapController.add(pushPayload);
      return;
    }
    final tmuxPayload = TmuxAlertNotificationPayload.decode(response.payload);
    if (tmuxPayload != null) {
      _tmuxAlertTapController.add(tmuxPayload);
      return;
    }
    final terminalPayload = TerminalNotificationPayload.decode(
      response.payload,
    );
    if (terminalPayload != null) {
      _terminalNotificationTapController.add(terminalPayload);
      return;
    }
    final acpPayload = AcpNotificationPayload.decode(response.payload);
    if (acpPayload == null || _openedRequests.contains(acpPayload.requestRef)) {
      return;
    }
    final action = AcpNotificationAction.fromId(response.actionId);
    if (defaultTargetPlatform == TargetPlatform.iOS &&
        response.notificationResponseType ==
            NotificationResponseType.selectedNotificationAction &&
        action != AcpNotificationAction.open &&
        acpPayload.requestRef != null &&
        response.id == acpNotificationIdFor(acpPayload)) {
      unawaited(_handleIosAction(acpPayload, action, response.input));
    } else {
      _openAcpRequest(acpPayload);
    }
  }

  Future<void> _handleIosAction(
    AcpNotificationPayload payload,
    AcpNotificationAction action,
    String? input,
  ) async {
    if (await onAcpAction?.call(payload, action, input) != true &&
        !isAcpRequestResolved(payload)) {
      _openAcpRequest(payload);
    }
  }
}

/// Provides access to local notifications.
final Provider<LocalNotificationService> localNotificationServiceProvider =
    Provider<LocalNotificationService>((ref) {
      final service = LocalNotificationService();
      ref.onDispose(service.dispose);
      return service;
    });
