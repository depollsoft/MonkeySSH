import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../../data/database/database.dart';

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

/// Shortcuts for the four switches. A combination outside these sets is
/// custom. Delivery settings and temporary mutes are independent.
enum HostNotificationPreset {
  /// Questions and approval requests only.
  attention({HostNotificationKind.agentAttention}),

  /// Questions, approvals and completed agent turns.
  completions({
    HostNotificationKind.agentAttention,
    HostNotificationKind.agentFinished,
  }),

  /// All four categories.
  all({...HostNotificationKind.values}),

  /// No notifications, even after a temporary mute ends.
  off({});

  const HostNotificationPreset(this.kinds);

  /// The switches this preset turns on.
  final Set<HostNotificationKind> kinds;
}

/// How many push event categories exist: attention, finished, bell, notice.
const pushEventCategoryCount = 4;

/// Applies a choice to the latest settings, even if a dialog opened earlier.
typedef HostAlertEdit = HostNotificationPrefs Function(HostNotificationPrefs);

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
    this.mutedUntilMs,
  });

  /// Reads the preferences stored on [host].
  factory HostNotificationPrefs.fromHost(Host host) => HostNotificationPrefs(
    agentAttention: host.notifyAgentAttention,
    agentFinished: host.notifyAgentFinished,
    windowAlerts: host.notifyWindowAlerts,
    shellNotifications: host.notifyShellNotifications,
    pushWhenClosed: host.pushWhenClosed,
    mutedUntilMs: host.notificationsMutedUntilMs,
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

  /// Absolute expiry. An expired value is inert, even without an app restart
  /// or a timer firing. Never replace the underlying preferences on expiry.
  final int? mutedUntilMs;

  /// Whether all alerts, including approvals, are temporarily silenced.
  bool isMuted({DateTime? now}) =>
      mutedUntilMs != null &&
      (now ?? clock.now()).millisecondsSinceEpoch < mutedUntilMs!;

  /// Whether [kind] may notify at delivery time.
  bool allows(HostNotificationKind kind, {DateTime? now}) =>
      !isMuted(now: now) && configured(kind);

  /// The underlying switch value, including while muted.
  bool configured(HostNotificationKind kind) => switch (kind) {
    HostNotificationKind.agentAttention => agentAttention,
    HostNotificationKind.agentFinished => agentFinished,
    HostNotificationKind.windowAlerts => windowAlerts,
    HostNotificationKind.shellNotifications => shellNotifications,
  };

  /// The exact match for the saved switches, or null for custom settings.
  HostNotificationPreset? get preset => HostNotificationPreset.values
      .where(
        (preset) => HostNotificationKind.values.every(
          (kind) => configured(kind) == preset.kinds.contains(kind),
        ),
      )
      .firstOrNull;

  /// Replaces only the kind switches.
  HostNotificationPrefs withPreset(
    HostNotificationPreset preset,
  ) => HostNotificationPrefs(
    agentAttention: preset.kinds.contains(HostNotificationKind.agentAttention),
    agentFinished: preset.kinds.contains(HostNotificationKind.agentFinished),
    windowAlerts: preset.kinds.contains(HostNotificationKind.windowAlerts),
    shellNotifications: preset.kinds.contains(
      HostNotificationKind.shellNotifications,
    ),
    pushWhenClosed: pushWhenClosed,
    mutedUntilMs: mutedUntilMs,
  );

  /// Silences this host until [until], or resumes its current choices now.
  HostNotificationPrefs withMuteUntil(DateTime? until) => HostNotificationPrefs(
    agentAttention: agentAttention,
    agentFinished: agentFinished,
    windowAlerts: windowAlerts,
    shellNotifications: shellNotifications,
    pushWhenClosed: pushWhenClosed,
    mutedUntilMs: until?.millisecondsSinceEpoch,
  );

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
    mutedUntilMs: mutedUntilMs,
  );

  /// Returns a copy with push while closed turned on or off.
  HostNotificationPrefs withPushWhenClosed({required bool enabled}) =>
      HostNotificationPrefs(
        agentAttention: agentAttention,
        agentFinished: agentFinished,
        windowAlerts: windowAlerts,
        shellNotifications: shellNotifications,
        pushWhenClosed: enabled,
        mutedUntilMs: mutedUntilMs,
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
      other.pushWhenClosed == pushWhenClosed &&
      other.mutedUntilMs == mutedUntilMs;

  @override
  int get hashCode => Object.hash(
    agentAttention,
    agentFinished,
    windowAlerts,
    shellNotifications,
    pushWhenClosed,
    mutedUntilMs,
  );
}
