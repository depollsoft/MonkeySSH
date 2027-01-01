import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../domain/services/local_notification_service.dart';

const _homeTabQueryKey = 'tab';
const _connectionsTabQueryValue = 'connections';

/// Query parameter that tells one navigation to home from the next.
const homeNavigationQueryKey = 'nav';

/// How a Live Activity tap should reveal the waiting section on Connections.
enum WaitingNavigation {
  /// A specific alert went away. Never guess which request replaced it.
  showList,

  /// The local count can open the sole live decision directly.
  openSingle,
}

int _homeNavigations = 0;

/// Builds a home route that selects [tab], such as `connections`.
///
/// Home keeps its state across navigations and the user can switch tabs
/// there, so each location is unique: without that, going to the tab home was
/// last sent to would change nothing.
String buildHomeTabLocation(String tab) => Uri(
  path: '/',
  queryParameters: <String, String>{
    _homeTabQueryKey: tab,
    homeNavigationQueryKey: '${++_homeNavigations}',
  },
).toString();

/// Builds the home route that should sit underneath a tmux alert terminal.
String buildTmuxAlertHomeLocation() =>
    buildHomeTabLocation(_connectionsTabQueryValue);

String _appendNotificationTapId(String location, String notificationTapId) {
  final targetUri = Uri.parse(location);
  return targetUri
      .replace(
        queryParameters: {
          ...targetUri.queryParameters,
          'notificationTap': notificationTapId,
        },
      )
      .toString();
}

/// Opens [targetLocation] above the Connections tab so system and predictive
/// Back match manual navigation.
void openNotificationStack({required GoRouter router, String? targetLocation}) {
  router.go(buildTmuxAlertHomeLocation());
  if (targetLocation == null) return;
  unawaited(router.push<void>(targetLocation));
}

/// Builds the terminal route for a tmux alert notification navigation.
String buildTmuxAlertNotificationTerminalLocation(
  TmuxAlertNotificationPayload payload, {
  required String notificationTapId,
}) => _appendNotificationTapId(
  buildTmuxAlertTerminalLocation(payload),
  notificationTapId,
);

/// Opens a tmux alert notification with the same stack as manual navigation.
void openTmuxAlertNotificationStack({
  required GoRouter router,
  required TmuxAlertNotificationPayload payload,
  required String notificationTapId,
}) => openNotificationStack(
  router: router,
  targetLocation: buildTmuxAlertNotificationTerminalLocation(
    payload,
    notificationTapId: notificationTapId,
  ),
);

/// Opens an ACP notification with Connections beneath its terminal so
/// system and predictive Back match manual navigation.
void openAcpNotificationStack({
  required GoRouter router,
  required AcpNotificationPayload payload,
  required String notificationTapId,
}) => openNotificationStack(
  router: router,
  targetLocation: _appendNotificationTapId(
    buildAcpNotificationLocation(payload),
    notificationTapId,
  ),
);

/// Builds the terminal route for a terminal desktop notification navigation.
String buildTerminalNotificationNavigationLocation(
  TerminalNotificationPayload payload, {
  required String notificationTapId,
}) => _appendNotificationTapId(
  buildTerminalNotificationLocation(payload),
  notificationTapId,
);

/// Opens a terminal desktop notification with the same stack as manual
/// navigation.
void openTerminalNotificationStack({
  required GoRouter router,
  required TerminalNotificationPayload payload,
  required String notificationTapId,
}) => openNotificationStack(
  router: router,
  targetLocation: buildTerminalNotificationNavigationLocation(
    payload,
    notificationTapId: notificationTapId,
  ),
);

/// Retains the latest tap until navigation is allowed after a frame.
class NotificationNavigationScheduler<T extends Object> {
  /// Creates a queue for one notification policy.
  NotificationNavigationScheduler({
    required this.canNavigate,
    required this.open,
  });

  /// Whether the owner is mounted and authentication permits navigation.
  final bool Function() canNavigate;

  /// Opens this notification type's destination.
  final void Function(T payload) open;
  T? _pending;
  bool _queued = false;

  /// Replaces a pending tap and requests navigation.
  void add(T payload) {
    _pending = payload;
    flush();
  }

  /// Puts back [payload] after it could not open, unless a newer payload
  /// is already waiting, which stays the one to open.
  void restore(T payload) {
    _pending ??= payload;
    flush();
  }

  /// Retries pending navigation, for example after unlocking.
  void flush() {
    if (_queued || _pending == null || !canNavigate()) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!canNavigate()) return;
      final payload = _pending;
      if (payload == null) return;
      _pending = null;
      open(payload);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}
