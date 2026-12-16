import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../models/host_notifications.dart';
import '../../models/monkeymux_acp_bridge.dart'
    show isValidMonkeyMuxAcpBridgeId;
import '../../models/tmux_state.dart';
import '../agent_notification_privacy.dart';
import '../agent_question_text.dart';

/// Identifies one conversation among the forks sharing a native agent bridge.
typedef PushNativeChat = ({String bridgeId, String sessionRef});

/// Matches the fixed-size reference MonkeyMux includes in encrypted pushes.
PushNativeChat? pushNativeChat(String? bridgeId, String? acpSessionId) =>
    bridgeId == null || acpSessionId == null || acpSessionId.isEmpty
    ? null
    : (
        bridgeId: bridgeId,
        sessionRef: sha256.convert(utf8.encode(acpSessionId)).toString(),
      );

/// Coarse event kinds a host can push (docs/push-notifications.md).
enum PushEventKind {
  /// A coding agent is waiting for a permission decision.
  permission,

  /// A coding agent is waiting for an answer.
  input,

  /// A coding agent finished its turn.
  finished,

  /// A terminal window rang the bell or posted a desktop notification.
  alert,

  /// The user asked for a test notification.
  test,

  /// A MonkeyMux window closed; clears its delivered notifications.
  clear;

  /// Parses a wire name, returning null for unknown kinds.
  static PushEventKind? tryParse(Object? value) {
    for (final kind in values) {
      if (kind.name == value) return kind;
    }
    return null;
  }
}

/// A decrypted event. Keep optional preview fields out of routes and logs.
@immutable
class PushEvent {
  /// Creates an event.
  const PushEvent({
    required this.hostRef,
    required this.kind,
    required this.timestamp,
    this.windowId,
    this.bridgeId,
    this.acpSessionRef,
    this.requestSequence,
    this.sessionName,
    this.alertCategories,
    this.agent,
    this.windowTitle,
    this.request = false,
    this.question,
    this.questionGrant,
    this.asked,
  });

  /// The host reference this device registered on the host.
  final String hostRef;

  /// What happened.
  final PushEventKind kind;

  /// When the host saw it.
  final DateTime timestamp;

  /// MonkeyMux window id such as `@3`, when the event names one.
  final String? windowId;

  /// Opaque id of the native agent bridge that raised this event, when known.
  final String? bridgeId;

  /// SHA-256 of the originating ACP session id, if the event names one chat.
  final String? acpSessionRef;

  /// Original bridge output sequence, used only to locate a review card.
  final int? requestSequence;

  /// MonkeyMux session owning [windowId], when the event names one.
  final String? sessionName;

  /// For an `alert`, whether it was a `bell`, a program's `notice`, or both.
  /// Null from helpers before 0.1.233, which do not say.
  final Set<String>? alertCategories;

  /// The agent the window runs, as MonkeyMux names it (such as `claude`),
  /// from 0.1.236 on when it knows.
  final String? agent;

  /// The window's title as the window bar shows it, from 0.1.237 on when it
  /// has one worth showing.
  final String? windowTitle;

  /// For an `alert`, whether the window's program was waiting on the user,
  /// so it belongs in the window's request slot (from 0.1.243 on).
  final bool request;

  /// Untrusted encrypted fields. Only [preview] can release display text.
  final String? question;

  /// Recipient-bound grant from this registration.
  final String? questionGrant;

  /// Original request time in seconds.
  final int? asked;

  /// No preview for a stale event or a different enrollment, workspace or device.
  String? preview(AgentAlertOptions options, String? device, DateTime now) {
    final text = question;
    final issued = asked;
    final seconds = now.millisecondsSinceEpoch ~/ 1000;
    final emitted = timestamp.millisecondsSinceEpoch ~/ 1000;
    if (kind != PushEventKind.input ||
        bridgeId == null ||
        acpSessionRef == null ||
        requestSequence == null ||
        windowId == null ||
        sessionName == null ||
        text == null ||
        !isPlainAgentQuestion(text) ||
        issued == null ||
        issued > emitted ||
        emitted > seconds + 30 ||
        seconds - issued > 300 ||
        questionGrant == null ||
        options.grant(device, hostRef, sessionName) != questionGrant) {
      return null;
    }
    return text;
  }

  /// Parses decrypted payload bytes, returning null for anything malformed.
  static PushEvent? tryParse(List<int> plaintext) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(plaintext));
    } on FormatException {
      return null;
    }
    // `1.0` is not an integer here or in the iOS extension.
    if (decoded is! Map<String, Object?> ||
        decoded['v'] is! int ||
        decoded['v'] != 1) {
      return null;
    }
    final hostRef = decoded['hostRef'];
    final kind = PushEventKind.tryParse(decoded['kind']);
    final ts = decoded['ts'];
    // Bounded so DateTime cannot overflow on a hostile value.
    if (hostRef is! String ||
        hostRef.isEmpty ||
        kind == null ||
        ts is! int ||
        ts < 0 ||
        ts > 1 << 40) {
      return null;
    }
    final window = decoded['window'];
    final bridge = decoded['bridgeId'];
    final sessionRef = decoded['acpSessionRef'];
    final session = decoded['sessionId'];
    final windowId = window is String && isValidTmuxWindowId(window)
        ? window
        : null;
    final sessionName = session is String && session.trim().isNotEmpty
        ? session
        : null;
    final alert = decoded['alert'];
    final agent = decoded['agent'];
    final title = decoded['title'];
    final sequence = decoded['requestSequence'];
    return PushEvent(
      hostRef: hostRef,
      kind: kind,
      requestSequence:
          sequence is int &&
              sequence > 0 &&
              bridge is String &&
              isValidMonkeyMuxAcpBridgeId(bridge) &&
              sessionRef is String &&
              isValidPushSessionRef(sessionRef) &&
              (kind == PushEventKind.input || kind == PushEventKind.permission)
          ? sequence
          : null,
      question: switch (decoded['question']) {
        final String value => value,
        _ => null,
      },
      questionGrant: switch (decoded['questionGrant']) {
        final String value => value,
        _ => null,
      },
      asked: switch (decoded['asked']) {
        final int value => value,
        _ => null,
      },
      timestamp: DateTime.fromMillisecondsSinceEpoch(ts * 1000, isUtc: true),
      windowId: windowId,
      acpSessionRef:
          sessionRef is String && _sessionRefPattern.hasMatch(sessionRef)
          ? sessionRef
          : null,
      bridgeId: bridge is String && isValidMonkeyMuxAcpBridgeId(bridge)
          ? bridge
          : null,
      sessionName: sessionName,
      alertCategories: alert is List
          ? {
              for (final category in alert.whereType<String>())
                if (category == 'bell' || category == 'notice') category,
            }
          : null,
      agent: agent is String && _agentPattern.hasMatch(agent) ? agent : null,
      windowTitle: title is String ? _cleanWindowTitle(title) : null,
      request: decoded['request'] == true,
    );
  }
}

final _sessionRefPattern = RegExp(r'^[a-f0-9]{64}$');

/// Whether [value] is a well-formed SHA-256 ACP session reference.
bool isValidPushSessionRef(String value) => _sessionRefPattern.hasMatch(value);

final _agentPattern = RegExp(r'^[a-z0-9-]{1,32}$');

/// Runs of whitespace and control characters, which a notification shows as
/// one space.
final _titleSpacePattern = RegExp(r'[\s\x00-\x1f\x7f-\x9f]+');

/// MonkeyMux cuts titles to 64 characters; anything longer is not from it.
String? _cleanWindowTitle(String title) {
  final cleaned = title.replaceAll(_titleSpacePattern, ' ').trim();
  if (cleaned.isEmpty || cleaned.runes.length > 64) return null;
  return cleaned;
}

/// Where a push notification tap should land.
@immutable
class PushNavigationTarget {
  /// Creates a target.
  const PushNavigationTarget({
    required this.hostId,
    required this.kind,
    this.sessionName,
    this.windowId,
    this.bridgeId,
    this.acpSessionRef,
    this.requestSequence,
    this.connectionId,
    this.obsoleteConnections = const {},
    this.route,
    this.alertCategories,
    this.timestamp,
  });

  /// The saved host.
  final int hostId;

  /// What happened, for snackbar wording.
  final PushEventKind kind;

  /// MonkeyMux session to attach, when known.
  final String? sessionName;

  /// MonkeyMux window to select, when known.
  final String? windowId;

  /// Opaque id of the native agent bridge that raised this event, when known.
  final String? bridgeId;

  /// SHA-256 of the originating ACP session id, if the event names one chat.
  final String? acpSessionRef;

  /// Original bridge output sequence, used only to locate a review card.
  final int? requestSequence;

  /// An existing connection to reuse, when one is attached to that session.
  final int? connectionId;

  /// In-memory destination for matching window updates after a disconnect.
  final NotificationRoute? route;

  /// Local connections to the previous destination of this host. Never
  /// serialized. Another connection to the same destination is still valid.
  final Set<int> obsoleteConnections;

  /// A reused session and window ID alone cannot distinguish destinations.
  bool canViewOn(int? id, {NotificationRoute? liveRoute}) =>
      (obsoleteConnections.isEmpty ||
          (id != null && !obsoleteConnections.contains(id))) &&
      // A cached target may predate the terminal that just took focus.
      (liveRoute == null || route == null || route!.matches(liveRoute));

  /// For an `alert`, its categories when the host said; see
  /// [PushEvent.alertCategories].
  final Set<String>? alertCategories;

  /// When the host emitted the event, when known.
  final DateTime? timestamp;

  /// Whether the target names a specific window.
  bool get hasWindow => sessionName != null && windowId != null;

  @override
  bool operator ==(Object other) =>
      other is PushNavigationTarget &&
      other.hostId == hostId &&
      other.kind == kind &&
      other.sessionName == sessionName &&
      other.windowId == windowId &&
      other.bridgeId == bridgeId &&
      other.acpSessionRef == acpSessionRef &&
      other.requestSequence == requestSequence &&
      other.connectionId == connectionId &&
      other.route == route &&
      setEquals(other.obsoleteConnections, obsoleteConnections);

  @override
  int get hashCode => Object.hash(
    hostId,
    kind,
    sessionName,
    windowId,
    bridgeId,
    acpSessionRef,
    requestSequence,
    connectionId,
    route,
    Object.hashAllUnordered(obsoleteConnections),
  );
}
