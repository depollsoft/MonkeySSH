import 'package:flutter/foundation.dart';

import '../../data/database/database.dart';

/// The remote account a live SSH connection actually reached.
typedef NotificationEndpoint = ({
  String hostname,
  int port,
  String username,
  int? jumpHostId,
});

/// The destination and push preferences read together, without credentials.
typedef HostNotificationSettings = ({
  NotificationEndpoint endpoint,
  String? sessionName,
  HostNotificationPrefs prefs,
});

/// Process-only destination for a window event. Retain no SSH credentials or
/// sessions. The route is never serialized, formatted or used as a payload ID.
@immutable
final class NotificationRoute {
  /// The destination followed by the hops the SSH client actually used.
  NotificationRoute(Iterable<NotificationEndpoint> hops)
    : _hops = List.unmodifiable(hops),
      _configured = false;

  /// A push names a saved host. Snapshot just that chain, including when
  /// every connection to the old destination has already gone away.
  NotificationRoute.saved(int hostId, Map<int, HostNotificationSettings> saved)
    : _hops = _chain(hostId, saved),
      _configured = true;

  final List<NotificationEndpoint> _hops;
  final bool _configured;

  static List<NotificationEndpoint> _chain(
    int hostId,
    Map<int, HostNotificationSettings> saved,
  ) {
    final seen = <int>{};
    final hops = <NotificationEndpoint>[];
    int? id = hostId;
    while (id != null && seen.add(id)) {
      final endpoint = saved[id]?.endpoint;
      if (endpoint == null) break;
      hops.add(endpoint);
      id = endpoint.jumpHostId;
    }
    return List.unmodifiable(hops);
  }

  /// Whether an edit could affect this live route. A Wi-Fi bypass leaves
  /// the remaining configured hops unknown until the database read finishes.
  bool mayUseGateway(int id) =>
      _hops.isEmpty ||
      _hops.last.jumpHostId != null ||
      _hops.any((hop) => hop.jumpHostId == id);

  /// Compare two live owners exactly. Against saved settings compare every
  /// used hop, allowing an intentional Wi-Fi bypass at the last live hop.
  bool matches(NotificationRoute other) {
    if (_configured == other._configured) return this == other;
    final live = _configured ? other : this;
    final saved = _configured ? this : other;
    if (live._hops.isEmpty || live._hops.length > saved._hops.length) {
      return false;
    }
    for (var i = 0; i < live._hops.length; i++) {
      if (live._hops[i] != saved._hops[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is NotificationRoute &&
      _configured == other._configured &&
      listEquals(_hops, other._hops);

  @override
  int get hashCode => Object.hash(_configured, Object.hashAll(_hops));
}

/// What a saved host opens after connecting, as far as notifications go.
enum HostSessionKind {
  /// A MonkeyMux session: coding agent turns and requests, window alerts,
  /// shell notifications, and push while MonkeySSH is closed.
  monkeyMux,

  /// A tmux session: window alerts and shell notifications while MonkeySSH
  /// runs.
  tmux,

  /// A plain shell: shell notifications while MonkeySSH runs.
  shell,
}

/// One kind of notification a host can raise.
enum HostNotificationKind {
  /// A coding agent needs approval, a file write, or an answer: a native
  /// agent chat, or a terminal agent that reports its status (OSC 7501).
  agentAttention,

  /// A coding agent finished its turn, in a native chat or a terminal window.
  agentFinished,

  /// A background multiplexer window rang the bell or showed activity.
  windowAlerts,

  /// A remote program posted a notification (OSC 9, 777 or 99).
  shellNotifications,
}

/// Which notifications a host's session can raise.
extension HostSessionKindNotifications on HostSessionKind {
  /// The kinds this session can raise, in display order.
  List<HostNotificationKind> get notificationKinds => switch (this) {
    HostSessionKind.monkeyMux => HostNotificationKind.values,
    HostSessionKind.tmux => const [
      HostNotificationKind.windowAlerts,
      HostNotificationKind.shellNotifications,
    ],
    HostSessionKind.shell => const [HostNotificationKind.shellNotifications],
  };

  /// Whether the host can push notifications while MonkeySSH is closed. Push
  /// travels through the MonkeyMux helper only.
  bool get canPushWhenClosed => this == HostSessionKind.monkeyMux;
}

/// How many push event categories exist: attention, finished, bell, notice.
const pushEventCategoryCount = 4;

/// A saved host's notification preferences. Each kind applies to every
/// notification from the host, shown by the app or pushed while it is closed.
@immutable
class HostNotificationPrefs {
  /// Creates preferences; everything is on by default.
  const HostNotificationPrefs({
    this.agentAttention = true,
    this.agentFinished = true,
    this.windowAlerts = true,
    this.shellNotifications = true,
    this.pushWhenClosed = true,
  });

  /// Reads the preferences stored on [host].
  factory HostNotificationPrefs.fromHost(Host host) => HostNotificationPrefs(
    agentAttention: host.notifyAgentAttention,
    agentFinished: host.notifyAgentFinished,
    windowAlerts: host.notifyWindowAlerts,
    shellNotifications: host.notifyShellNotifications,
    pushWhenClosed: host.pushWhenClosed,
  );

  /// Whether a native agent may notify when it needs the user.
  final bool agentAttention;

  /// Whether a native agent may notify when it finishes its turn.
  final bool agentFinished;

  /// Whether background window alerts may notify.
  final bool windowAlerts;

  /// Whether notifications posted by remote programs may show.
  final bool shellNotifications;

  /// Whether the host may push while MonkeySSH is closed.
  final bool pushWhenClosed;

  /// Whether [kind] may notify.
  bool allows(HostNotificationKind kind) => switch (kind) {
    HostNotificationKind.agentAttention => agentAttention,
    HostNotificationKind.agentFinished => agentFinished,
    HostNotificationKind.windowAlerts => windowAlerts,
    HostNotificationKind.shellNotifications => shellNotifications,
  };

  /// Returns a copy with [kind] turned on or off.
  HostNotificationPrefs withKind(
    HostNotificationKind kind, {
    required bool enabled,
  }) => HostNotificationPrefs(
    agentAttention: kind == HostNotificationKind.agentAttention
        ? enabled
        : agentAttention,
    agentFinished: kind == HostNotificationKind.agentFinished
        ? enabled
        : agentFinished,
    windowAlerts: kind == HostNotificationKind.windowAlerts
        ? enabled
        : windowAlerts,
    shellNotifications: kind == HostNotificationKind.shellNotifications
        ? enabled
        : shellNotifications,
    pushWhenClosed: pushWhenClosed,
  );

  /// Returns a copy with push while closed turned on or off.
  HostNotificationPrefs withPushWhenClosed({required bool enabled}) =>
      HostNotificationPrefs(
        agentAttention: agentAttention,
        agentFinished: agentFinished,
        windowAlerts: windowAlerts,
        shellNotifications: shellNotifications,
        pushWhenClosed: enabled,
      );

  /// The push event categories the host may send, as `push_register`'s
  /// `events` (see docs/push-notifications.md).
  List<String> get pushEvents => [
    if (agentAttention) 'attention',
    if (agentFinished) 'finished',
    if (windowAlerts) 'bell',
    if (shellNotifications) 'notice',
  ];

  @override
  bool operator ==(Object other) =>
      other is HostNotificationPrefs &&
      other.agentAttention == agentAttention &&
      other.agentFinished == agentFinished &&
      other.windowAlerts == windowAlerts &&
      other.shellNotifications == shellNotifications &&
      other.pushWhenClosed == pushWhenClosed;

  @override
  int get hashCode => Object.hash(
    agentAttention,
    agentFinished,
    windowAlerts,
    shellNotifications,
    pushWhenClosed,
  );
}
