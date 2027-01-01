import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart'
    show SynchronousFuture, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/models/host_notifications.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/background_ssh_service.dart';
import '../domain/services/host_notification_prefs_reader.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/monkeymux_service.dart';
import '../domain/services/push/push_event.dart';
import '../domain/services/push/push_messaging_gateway.dart';
import '../domain/services/push/push_notification_service.dart';
import '../domain/services/settings_service.dart';
import '../domain/services/ssh_service.dart';
import '../presentation/providers/push_page_focus.dart';
import 'notification_navigation.dart';
import 'router.dart';

final _terminalPathPattern = RegExp(r'^/terminal/(\d+)$');

/// Builds the terminal location a push notification tap opens.
///
/// A target that names a window opens that MonkeyMux session and selects the
/// window, which shows a native agent window as its chat. Native agent pushes
/// also carry the opaque bridge id (and session reference when known) so the
/// terminal opens the exact native chat directly. The URL stays inside the
/// app's router and is never logged.
String buildPushNotificationTerminalLocation(
  PushNavigationTarget target, {
  required String notificationTapId,
}) => Uri(
  path: '/terminal/${target.hostId}',
  queryParameters: <String, String>{
    if (target.connectionId case final int connectionId)
      'connectionId': '$connectionId',
    if (target.hasWindow) ...<String, String>{
      'tmuxSession': target.sessionName!,
      // The id selects the window; the route still requires an index.
      'tmuxWindow': '0',
      'tmuxWindowId': target.windowId!,
    },
    if (target.bridgeId case final String bridgeId) ...<String, String>{
      acpAgentChatBridgeQueryKey: bridgeId,
      if (target.acpSessionRef case final String sessionRef)
        acpAgentChatSessionRefQueryKey: sessionRef,
    },
    'notificationTap': notificationTapId,
  },
).toString();

/// Opens a push notification with Connections beneath the terminal, matching
/// manual navigation. A test notification, or one that could not be read,
/// only opens Connections.
void openPushNotificationStack({
  required GoRouter router,
  required PushNavigationTarget? target,
  required String notificationTapId,
}) => openNotificationStack(
  router: router,
  targetLocation: target == null || target.kind == PushEventKind.test
      ? null
      : buildPushNotificationTerminalLocation(
          target,
          notificationTapId: notificationTapId,
        ),
);

/// Snackbar text for a push that arrived while the app was open.
String pushForegroundMessage(PushEventKind kind) => switch (kind) {
  PushEventKind.permission => 'An agent is waiting for your approval.',
  PushEventKind.input => 'An agent is waiting for your answer.',
  PushEventKind.finished => 'An agent finished its turn.',
  PushEventKind.alert => 'A terminal window wants your attention.',
  PushEventKind.test => 'Test notification received. Push is working.',
  PushEventKind.clear => '',
};

/// Whether [focus], the page on screen, shows exactly what the push for
/// [target] was about: its window, or its native chat.
bool pushFocusShowsTarget(PushPageFocus focus, PushNavigationTarget target) {
  if (target.kind == PushEventKind.test ||
      target.kind == PushEventKind.clear ||
      focus.hostId != target.hostId) {
    return false;
  }
  // A chat covers its page's terminal, whose window the page still names.
  if (target.bridgeId != null || focus.bridgeId != null) {
    final chat = pushNativeChat(focus.bridgeId, focus.acpSessionId);
    return chat != null &&
        chat.bridgeId == target.bridgeId &&
        chat.sessionRef == target.acpSessionRef;
  }
  return target.hasWindow &&
      focus.sessionName == target.sessionName &&
      focus.windowId == target.windowId;
}

/// Whether [focus] shows what a notification the app raised itself was
/// about, going by its tap [payload]. A tmux window is never matched: the
/// page does not say which one it shows, and the window bar clears its bells.
bool pushFocusShowsLocalNotification(PushPageFocus focus, String payload) {
  if (AcpNotificationPayload.decode(payload) case final chat?) {
    return chat.hostId == focus.hostId &&
        chat.bridgeId == focus.bridgeId &&
        chat.acpSessionId == focus.acpSessionId;
  }
  // A chat covers its page's terminal, whose window the page still names.
  if (focus.bridgeId != null) return false;
  if (TmuxAlertNotificationPayload.decode(payload) case final alert?) {
    return alert.hostId == focus.hostId &&
        alert.windowId != null &&
        alert.windowId == focus.windowId &&
        alert.tmuxSessionName == focus.sessionName;
  }
  if (TerminalNotificationPayload.decode(payload) case final notice?) {
    if (notice.hostId != focus.hostId) return false;
    // A plain shell has neither a session nor a window, only its connection.
    if (notice.tmuxSessionName == null && notice.tmuxWindowId == null) {
      return focus.sessionName == null &&
          focus.windowId == null &&
          notice.connectionId == focus.connectionId;
    }
    // Any connection to the session shows the same window.
    return notice.tmuxWindowId != null &&
        notice.tmuxWindowId == focus.windowId &&
        notice.tmuxSessionName == focus.sessionName;
  }
  return false;
}

/// Whether [state] indicates that the MonkeyMux window or native agent bridge
/// named by [target] has been closed.
bool pushClosedStateMatchesTarget(
  MonkeyMuxSessionWindowState state,
  PushNavigationTarget target,
) {
  if (target.kind == PushEventKind.test ||
      target.kind == PushEventKind.clear ||
      target.hostId != state.hostId) {
    return false;
  }
  if (state.maxTimestamp != null &&
      target.timestamp != null &&
      target.timestamp!.isAfter(state.maxTimestamp!)) {
    return false;
  }
  if (target.bridgeId != null &&
      state.closedBridgeIds.contains(target.bridgeId)) {
    return true;
  }
  return target.hasWindow &&
      target.sessionName == state.sessionName &&
      state.isWindowClosed(target.windowId!);
}

/// Whether [state] indicates that the MonkeyMux window or native agent bridge
/// behind a local notification [payload] has been closed.
bool pushClosedStateMatchesLocalNotification(
  MonkeyMuxSessionWindowState state,
  String payload,
) {
  if (AcpNotificationPayload.decode(payload) case final chat?) {
    if (chat.hostId != state.hostId) return false;
    if (state.closedBridgeIds.contains(chat.bridgeId)) return true;
    return chat.tmuxSessionName == state.sessionName &&
        chat.tmuxWindowId != null &&
        state.isWindowClosed(chat.tmuxWindowId!);
  }
  if (TmuxAlertNotificationPayload.decode(payload) case final alert?) {
    return alert.hostId == state.hostId &&
        alert.tmuxSessionName == state.sessionName &&
        alert.windowId != null &&
        state.isWindowClosed(alert.windowId!);
  }
  if (TerminalNotificationPayload.decode(payload) case final notice?) {
    return notice.hostId == state.hostId &&
        notice.tmuxSessionName == state.sessionName &&
        notice.tmuxWindowId != null &&
        state.isWindowClosed(notice.tmuxWindowId!);
  }
  return false;
}

@immutable
class _PushTap {
  const _PushTap(
    this.target, {
    this.sourcePage,
    this.waiting,
    this.activityGeneration,
  });

  final PushNavigationTarget? target;
  final WaitingNavigation? waiting;
  final int? activityGeneration;

  /// Only the in-app Open button can reuse the terminal it was tapped on.
  final LocalKey? sourcePage;
}

/// Wires Firebase push messages to navigation, reports app visibility to the
/// push controller, and removes notifications for what the user opens
/// without tapping them. Local iOS Live Activities also work without push.
class PushNotificationBridge extends ConsumerStatefulWidget {
  /// Creates the bridge around [child].
  const PushNotificationBridge({required this.child, super.key});

  /// The app.
  final Widget child;

  @override
  ConsumerState<PushNotificationBridge> createState() =>
      _PushNotificationBridgeState();
}

class _LiveActivityTapObserver with WidgetsBindingObserver {
  _LiveActivityTapObserver(this._openLiveActivity);

  final Future<void> Function(String? digest, {required bool waiting})
  _openLiveActivity;

  // Registered before the general link handler. An external URL is never
  // trusted as a push payload. Only a match still in Notification Center can
  // take the ordinary push tap path, including its app-lock gate.
  @override
  Future<bool> didPushRouteInformation(RouteInformation routeInformation) {
    final uri = routeInformation.uri;
    if (uri.scheme != 'monkeyssh' || uri.host != 'activity') {
      return super.didPushRouteInformation(routeInformation);
    }
    if (uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasQuery ||
        uri.hasFragment) {
      return SynchronousFuture(true);
    }
    if (uri.path == '/waiting') {
      unawaited(_openLiveActivity(null, waiting: true));
    } else if (RegExp(r'^/(waiting/)?([a-f0-9]{64})$').firstMatch(uri.path)
        case final match?) {
      unawaited(_openLiveActivity(match[2], waiting: match[1] != null));
    }
    return SynchronousFuture(true);
  }
}

class _PushNotificationBridgeState
    extends ConsumerState<PushNotificationBridge> {
  _LiveActivityTapObserver? _activityTaps;
  int _activityTapGeneration = 0;
  AppLifecycleListener? _lifecycle;
  StreamSubscription<PushRemoteMessage>? _foregroundMessages;
  StreamSubscription<PushRemoteMessage>? _openedMessages;
  StreamSubscription<String>? _localPushTaps;
  StreamSubscription<MonkeyMuxSessionWindowState>? _windowStates;
  ProviderSubscription<AuthState>? _authSubscription;
  ProviderSubscription<GoRouter>? _routerSubscription;
  GoRouter? _router;
  LocalKey? _focusPage;
  ProviderSubscription<PushPageFocus?>? _focus;
  final _notices = <_ViewableNotice>{};
  final _pendingClosedStates = <MonkeyMuxSessionWindowState>[];

  /// Recent explicit window/bridge closes retained so a foreground alert
  /// resolved or arriving right after a close does not show a stale snackbar.
  final _closedStates = <MonkeyMuxSessionWindowState>[];

  /// Per-in-flight foreground message logs of window states that arrived while
  /// the message was awaiting decryption or preference reads.
  final _inFlightForeground = <List<MonkeyMuxSessionWindowState>>[];
  static const _maxClosedStates = 64;
  bool _active = false;
  bool _foreground = true;

  /// The focus whose notifications were last removed, so a page rebuild
  /// does not list them again.
  PushPageFocus? _sweptFocus;
  bool _sweeping = false;
  bool _sweepAgain = false;

  /// What each delivered push names, so one that stays in the list is opened
  /// once. One that could not be read is tried again: the keychain or the
  /// host list may only have been out of reach.
  final _deliveredTargets = <String, PushNavigationTarget>{};

  /// Payloads of the taps already opened. When FCM started the process just
  /// before the tap, Android delivers that tap through both
  /// `onMessageOpenedApp` and `getInitialMessage`, and opening it twice
  /// stacked two terminals that each connected to the host. A payload is
  /// unique to its message (fresh key and nonce), so it identifies the tap.
  final _openedPayloads = <String>{};

  late final _navigation = NotificationNavigationScheduler<_PushTap>(
    canNavigate: () {
      final auth = ref.read(authStateProvider);
      return mounted && auth != AuthState.unknown && auth != AuthState.locked;
    },
    open: (tap) {
      // Unlocking can flush a queued tap during a newer activity lookup.
      if (tap.activityGeneration != null &&
          tap.activityGeneration != _activityTapGeneration) {
        return;
      }
      if (tap.waiting case final waiting?) {
        ref
            .read(routerProvider)
            .go(buildTmuxAlertHomeLocation(), extra: waiting);
        return;
      }
      final page = tap.sourcePage;
      final target = tap.target;
      if (page != null &&
          page == _focusPage &&
          _foreground &&
          target != null &&
          ref.read(pushPageFocusProvider(page).notifier).tryOpen(target)) {
        return;
      }
      openPushNotificationStack(
        router: ref.read(routerProvider),
        target: target,
        notificationTapId: 'push-${DateTime.now().microsecondsSinceEpoch}',
      );
    },
  );

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _handleLifecycle);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground =
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    // The router is rebuilt on auth transitions, which happen while the app
    // starts. Following only the first one left presence on a discarded
    // router whose location stayed `/`, so no device ever reported watching
    // a terminal and hosts pushed alerts for the window on screen.
    _routerSubscription = ref.listenManual<GoRouter>(
      routerProvider,
      (previous, next) => _followRouter(next, report: previous != null),
      fireImmediately: true,
    );
    _windowStates = ref
        .read(monkeyMuxSessionWindowStatesProvider)
        .listen(_handleWindowState);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reportVisibility());
    _active = ref.read(pushNotificationsAvailableProvider);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final observer = _activityTaps = _LiveActivityTapObserver(
        _openLiveActivity,
      );
      WidgetsBinding.instance.addObserver(observer);
    }
    if (!_active && _activityTaps == null) return;
    _authSubscription = ref.listenManual<AuthState>(
      authStateProvider,
      (_, _) => _navigation.flush(),
    );
    if (!_active) return;
    // Builds the controller, which loads settings and starts host sync.
    ref.read(pushNotificationControllerProvider);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      ref.listenManual(
        pushNotificationControllerProvider.select(
          (state) =>
              state.enabled &&
              state.failure != PushSetupFailure.permissionDenied,
        ),
        (_, enabled) {
          final controller = ref.read(
            pushNotificationControllerProvider.notifier,
          );
          unawaited(
            BackgroundSshService.setLiveActivityPush(
              enabled ? controller.setLiveActivityToken : null,
            ),
          );
          if (!enabled) controller.setLiveActivityToken(null);
        },
        fireImmediately: true,
      );
    }
    final gateway = ref.read(pushMessagingGatewayProvider);
    _foregroundMessages = gateway.onMessage.listen(_handleForegroundMessage);
    _openedMessages = gateway.onMessageOpenedApp.listen(_handleOpenedMessage);
    unawaited(_handleInitialMessage(gateway));
    // Android shows data-only pushes itself, so their taps come back through
    // the local notification plugin instead of FCM.
    final notifications = ref.read(localNotificationServiceProvider);
    _localPushTaps = notifications.pushNotificationTaps.listen(
      (payload) => unawaited(_handleOpenedMessage(_localPushMessage(payload))),
    );
    unawaited(_handleLaunchPush(notifications));
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _routerSubscription?.close();
    _focus?.close();
    _router?.routerDelegate.removeListener(_reportVisibility);
    unawaited(_windowStates?.cancel());
    _authSubscription?.close();
    if (_activityTaps case final observer?) {
      WidgetsBinding.instance.removeObserver(observer);
      if (_active) unawaited(BackgroundSshService.setLiveActivityPush(null));
    }
    if (_active) {
      unawaited(_foregroundMessages?.cancel());
      unawaited(_openedMessages?.cancel());
      unawaited(_localPushTaps?.cancel());
    }
    super.dispose();
  }

  /// Moves the visibility listener to [router], the one the app now shows.
  void _followRouter(GoRouter router, {required bool report}) {
    if (identical(router, _router)) return;
    _router?.routerDelegate.removeListener(_reportVisibility);
    router.routerDelegate.addListener(_reportVisibility);
    _router = router;
    if (report) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportVisibility());
    }
  }

  void _handleLifecycle(AppLifecycleState state) {
    final foreground = switch (state) {
      AppLifecycleState.resumed || AppLifecycleState.inactive => true,
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
    };
    // What arrived while the app was away, or under a system overlay, is
    // listed again.
    if (state == AppLifecycleState.resumed) _sweptFocus = null;
    if (foreground == _foreground) {
      _sweepViewedNotifications();
      return;
    }
    _foreground = foreground;
    _reportVisibility();
    if (foreground && _active) unawaited(_handleActivityPush());
  }

  /// Opens a push whose tap started a new activity on the running engine
  /// (see LocalNotificationService.currentActivityPushPayload). A payload
  /// already opened is dropped by [_handleOpenedMessage].
  Future<void> _handleActivityPush() async {
    final String? payload;
    try {
      payload = await ref
          .read(localNotificationServiceProvider)
          .currentActivityPushPayload();
    } on Object {
      return;
    }
    if (payload != null && mounted) {
      await _handleOpenedMessage(_localPushMessage(payload));
    }
  }

  void _reportVisibility() {
    if (!mounted) return;
    final router = _router;
    final route =
        router == null || router.routerDelegate.currentConfiguration.isEmpty
        ? null
        : router.state;
    final match = route == null
        ? null
        : _terminalPathPattern.firstMatch(route.uri.path);
    final hostId = match == null ? null : int.tryParse(match.group(1)!);
    final page = hostId != null || route?.uri.path == acpAgentChatRoutePath
        ? route?.pageKey
        : null;
    if (_focusPage != page) {
      _focus?.close();
      _focusPage = page;
      _focus = page == null
          ? null
          : ref.listenManual(
              pushPageFocusProvider(page),
              (_, _) => _reportVisibility(),
            );
    }
    _sweepViewedNotifications();
    if (!_active) return;
    final focus = _focus?.read();
    final connectionId =
        (focus?.hostId == hostId ? focus?.connectionId : null) ??
        int.tryParse(route?.uri.queryParameters['connectionId'] ?? '');
    final chat = focus != null && focus.hostId == hostId
        ? pushNativeChat(focus.bridgeId, focus.acpSessionId)
        : null;
    // A chat still starting has no session reference. Reporting a foreground
    // connection without one would claim the terminal underneath it.
    final viewing =
        _foreground &&
        hostId != null &&
        (focus == null
            ? route?.uri.queryParameters[acpAgentChatBridgeQueryKey] == null
            : focus.connectionId != null &&
                  (focus.bridgeId == null || chat != null));
    final controller = ref.read(pushNotificationControllerProvider.notifier)
      ..reportVisibility(
        foreground: _foreground,
        viewedHostId: viewing ? hostId : null,
        viewedChat: viewing ? chat : null,
        viewedConnectionId: viewing ? connectionId : null,
      );
    for (final notice in _notices) {
      if (_shouldSuppress(controller, notice.target)) {
        notice.value = true;
      }
    }
  }

  /// The page the user is looking at, or null when the app is in the
  /// background or shows neither a terminal nor a chat.
  PushPageFocus? _viewedFocus() => _foreground ? _focus?.read() : null;

  /// Removes the delivered notifications for the window or chat on screen:
  /// the user has seen what they were about, so they need not tap them.
  void _sweepViewedNotifications() {
    final focus = _viewedFocus();
    if (focus == null) {
      _sweptFocus = null;
      return;
    }
    if (focus == _sweptFocus) return;
    if (_sweeping) {
      _sweepAgain = true;
      return;
    }
    _sweptFocus = focus;
    _startSweep();
  }

  /// Dismisses foreground banners and removes delivered notifications for
  /// MonkeyMux windows that closed.
  void _handleWindowState(MonkeyMuxSessionWindowState state) {
    if (!mounted) return;
    _recordClosedState(state);
    for (final inFlight in _inFlightForeground) {
      inFlight.add(state);
    }
    for (final notice in _notices) {
      if (pushClosedStateMatchesTarget(state, notice.target)) {
        notice.value = true;
      }
    }
    _pendingClosedStates.add(state);
    if (_sweeping) {
      _sweepAgain = true;
      return;
    }
    _startSweep();
  }

  void _recordClosedState(MonkeyMuxSessionWindowState state) {
    if (state.liveWindowIds case final Set<String> live) {
      for (var i = _closedStates.length - 1; i >= 0; i--) {
        final existing = _closedStates[i];
        if (existing.hostId != state.hostId ||
            existing.sessionName != state.sessionName) {
          continue;
        }
        final remainingClosed = {
          for (final id in existing.closedWindowIds)
            if (!live.contains(id)) id,
        };
        if (remainingClosed.isEmpty && existing.closedBridgeIds.isEmpty) {
          _closedStates.removeAt(i);
        } else {
          _closedStates[i] = MonkeyMuxSessionWindowState(
            hostId: existing.hostId,
            sessionName: existing.sessionName,
            closedWindowIds: remainingClosed,
            closedBridgeIds: existing.closedBridgeIds,
            maxTimestamp: existing.maxTimestamp,
          );
        }
      }
    }
    if (state.closedWindowIds.isEmpty && state.closedBridgeIds.isEmpty) return;
    _closedStates.add(
      MonkeyMuxSessionWindowState(
        hostId: state.hostId,
        sessionName: state.sessionName,
        closedWindowIds: state.closedWindowIds,
        closedBridgeIds: state.closedBridgeIds,
        maxTimestamp: state.maxTimestamp,
      ),
    );
    if (_closedStates.length > _maxClosedStates) {
      _closedStates.removeRange(0, _closedStates.length - _maxClosedStates);
    }
  }

  bool _isClosedTarget(
    PushNavigationTarget target,
    List<MonkeyMuxSessionWindowState> arrivedDuringAwait,
  ) =>
      _closedStates.any(
        (state) => pushClosedStateMatchesTarget(state, target),
      ) ||
      arrivedDuringAwait.any(
        (state) => pushClosedStateMatchesTarget(state, target),
      );

  void _startSweep() {
    _sweeping = true;
    unawaited(
      _removeDeliveredNotifications().whenComplete(() {
        _sweeping = false;
        if (!_sweepAgain || !mounted) return;
        _sweepAgain = false;
        if (_pendingClosedStates.isNotEmpty) {
          final focus = _viewedFocus();
          if (focus != null) _sweptFocus = focus;
          _startSweep();
        } else {
          _sweepViewedNotifications();
        }
      }),
    );
  }

  Future<void> _removeDeliveredNotifications() async {
    final closedStates = List<MonkeyMuxSessionWindowState>.of(
      _pendingClosedStates,
    );
    _pendingClosedStates.clear();
    final notifications = ref.read(localNotificationServiceProvider);
    try {
      final delivered = await notifications.deliveredNotifications();
      if (!mounted) return;
      final pushes = {
        for (final notification in delivered) ?notification.pushPayload,
      };
      _deliveredTargets.removeWhere((payload, _) => !pushes.contains(payload));
      if (_active) {
        final controller = ref.read(
          pushNotificationControllerProvider.notifier,
        );
        for (final payload in pushes) {
          if (_deliveredTargets.containsKey(payload)) continue;
          final target = await controller.resolve(
            PushRemoteMessage(data: {'v': '1', 'p': payload}),
          );
          if (!mounted) return;
          if (target != null) _deliveredTargets[payload] = target;
        }
      }
      // The user may have moved on while the pushes were opened.
      final focus = _viewedFocus();
      if (focus == null && closedStates.isEmpty) return;
      final removable = [
        for (final notification in delivered)
          if (switch (notification) {
            DeliveredNotification(:final String pushPayload) =>
              switch (_deliveredTargets[pushPayload]) {
                final target? =>
                  (focus != null && pushFocusShowsTarget(focus, target)) ||
                      closedStates.any(
                        (state) => pushClosedStateMatchesTarget(state, target),
                      ),
                null => false,
              },
            DeliveredNotification(:final String payload) =>
              (focus != null &&
                      pushFocusShowsLocalNotification(focus, payload)) ||
                  closedStates.any(
                    (state) =>
                        pushClosedStateMatchesLocalNotification(state, payload),
                  ),
            _ => false,
          })
            notification,
      ];
      if (removable.isEmpty) return;
      final removed = await notifications.removeDeliveredNotifications(
        removable,
      );
      if (!mounted) return;
      // A program must not be told its notification still shows. Only for
      // what was removed: one replaced meanwhile keeps its own expiry.
      final closeTerminalNotification = ref.read(
        terminalNotificationViewedHandlerProvider,
      );
      for (final notification in removed) {
        if (TerminalNotificationPayload.decode(notification.payload)
            case final notice?) {
          closeTerminalNotification(notice);
        }
      }
    } on Object {
      // Best effort: what could not be removed stays until the user clears
      // it.
    }
  }

  bool _shouldSuppress(
    PushNotificationController controller,
    PushNavigationTarget target,
  ) {
    final focus = _viewedFocus();
    if (focus != null && target.kind != PushEventKind.test) {
      if (focus.hostId != target.hostId) return false;
      if (target.bridgeId != null ||
          (focus.bridgeId != null && target.kind != PushEventKind.alert)) {
        final chat = pushNativeChat(focus.bridgeId, focus.acpSessionId);
        return chat != null &&
            chat.bridgeId == target.bridgeId &&
            chat.sessionRef == target.acpSessionRef;
      }
      if (target.hasWindow &&
          focus.sessionName != null &&
          focus.windowId != null) {
        if (focus.sessionName != target.sessionName) return false;
        if (focus.windowId != target.windowId) {
          return target.kind == PushEventKind.alert;
        }
        if (focus.bridgeId == null) return true;
        // A chat pauses the active terminal stream. Older helpers cannot
        // forward its alert to the bar, so only drop an actual duplicate.
        return [false, true].any(
          (request) => windowNotificationSlots.isClaimed(
            buildWindowNotificationId(
              target.hostId,
              target.sessionName!,
              target.windowId!,
              request: request,
            ),
          ),
        );
      }
    }
    return target.bridgeId == null &&
        controller.shouldSuppressInForeground(target);
  }

  Future<void> _openLiveActivity(
    String? digest, {
    required bool waiting,
  }) async {
    final generation = ++_activityTapGeneration;
    if (digest == null) {
      _navigation.add(
        _PushTap(
          null,
          waiting: WaitingNavigation.openSingle,
          activityGeneration: generation,
        ),
      );
      return;
    }

    // Each activity link is a new user action, independent of the duplicate
    // FCM callbacks tracked in _openedPayloads. A cancelled tap can be retried.
    final payload = await _deliveredActivityPayload(digest);
    if (!mounted || generation != _activityTapGeneration) return;
    if (payload == null && !waiting) return;
    final target = payload == null
        ? null
        : await ref
              .read(pushNotificationControllerProvider.notifier)
              .resolve(_localPushMessage(payload));
    if (!mounted ||
        generation != _activityTapGeneration ||
        target?.kind == PushEventKind.clear) {
      return;
    }
    // A bridge can serve multiple forks. Without the reference, following
    // the bridge would pick whichever conversation happened to load first.
    final exact =
        target != null &&
        (target.bridgeId == null
            ? target.hasWindow
            : target.acpSessionRef != null);
    _navigation.add(
      _PushTap(
        target,
        waiting: waiting && !exact ? WaitingNavigation.showList : null,
        activityGeneration: generation,
      ),
    );
  }

  Future<String?> _deliveredActivityPayload(String digest) async {
    if (!_active) return null;
    final List<DeliveredNotification> delivered;
    try {
      delivered = await ref
          .read(localNotificationServiceProvider)
          .deliveredNotifications();
    } on Object {
      return null;
    }
    for (final notification in delivered) {
      final payload = notification.pushPayload;
      if (payload != null &&
          sha256.convert(utf8.encode(payload)).toString() == digest) {
        return payload;
      }
    }
    return null;
  }

  Future<void> _handleInitialMessage(PushMessagingGateway gateway) async {
    final PushRemoteMessage? message;
    try {
      message = await gateway.getInitialMessage();
    } on Object {
      return;
    }
    if (message != null) await _handleOpenedMessage(message);
  }

  Future<void> _handleLaunchPush(LocalNotificationService notifications) async {
    final String? payload;
    try {
      payload = await notifications.consumeLaunchPushPayload();
    } on Object {
      return;
    }
    if (payload != null) await _handleOpenedMessage(_localPushMessage(payload));
  }

  static PushRemoteMessage _localPushMessage(String payload) =>
      PushRemoteMessage(data: {'v': '1', 'p': payload});

  Future<void> _handleOpenedMessage(PushRemoteMessage message) async {
    final payload = message.encryptedPayload;
    if (payload == null || !_openedPayloads.add(payload)) return;
    if (_openedPayloads.length > 32) {
      _openedPayloads.remove(_openedPayloads.first);
    }
    final target = await ref
        .read(pushNotificationControllerProvider.notifier)
        .resolve(message);
    if (!mounted || target?.kind == PushEventKind.clear) return;
    _navigation.add(_PushTap(target));
  }

  bool _allowed(PushNavigationTarget target, HostNotificationPrefs prefs) =>
      pushKindAllowedByHost(
        target.kind,
        ref.read(terminalNotificationsNotifierProvider)
            ? prefs
            : prefs.withKind(
                HostNotificationKind.shellNotifications,
                enabled: false,
              ),
        alertCategories: target.alertCategories,
      );

  Future<void> _handleForegroundMessage(PushRemoteMessage message) async {
    if (message.encryptedPayload == null) return;
    final arrivedDuringAwait = <MonkeyMuxSessionWindowState>[];
    _inFlightForeground.add(arrivedDuringAwait);
    final PushNavigationTarget? target;
    final HostNotificationPrefs prefs;
    final PushNotificationController controller;
    try {
      controller = ref.read(pushNotificationControllerProvider.notifier);
      target = await controller.resolve(message);
      if (!mounted || target == null) return;
      if (target.kind == PushEventKind.clear) {
        if (target.hasWindow) {
          _handleWindowState(
            MonkeyMuxSessionWindowState(
              hostId: target.hostId,
              sessionName: target.sessionName!,
              closedWindowIds: {target.windowId!},
              closedBridgeIds: {?target.bridgeId},
              maxTimestamp: target.timestamp,
            ),
          );
        }
        return;
      }
      if (_shouldSuppress(controller, target) ||
          _isClosedTarget(target, arrivedDuringAwait)) {
        return;
      }
      // A registration can lag a change to the host's kinds until the host is
      // reached again; what the user turned off does not show here either.
      prefs = await ref.read(hostNotificationPrefsReaderProvider)(
        target.hostId,
      );
      if (!mounted) return;
      if (_shouldSuppress(controller, target) ||
          _isClosedTarget(target, arrivedDuringAwait) ||
          !_allowed(target, prefs)) {
        return;
      }
    } finally {
      _inFlightForeground.remove(arrivedDuringAwait);
    }
    final navigatorContext = ref
        .read(routerProvider)
        .routerDelegate
        .navigatorKey
        .currentContext;
    if (navigatorContext == null || !navigatorContext.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(navigatorContext);
    if (messenger == null) return;
    // A test names nothing the user could open.
    final notice = target.kind == PushEventKind.test
        ? null
        : _ViewableNotice(target);
    final snackBar = SnackBar(
      content: Text(pushForegroundMessage(target.kind)),
      // A request waits for the user; a finished turn expires.
      persist: target.kind == PushEventKind.finished ? false : null,
      action: target.kind == PushEventKind.test
          ? null
          : SnackBarAction(
              label: 'Open',
              onPressed: () =>
                  _navigation.add(_PushTap(target, sourcePage: _focusPage)),
            ),
    );
    if (notice == null) {
      messenger.showSnackBar(snackBar);
      return;
    }
    // A banner can sit behind another request indefinitely. Stop both
    // visible and queued notices as soon as their host silences them.
    var latest = prefs;
    void recheck() {
      if (!_allowed(notice.target, latest)) notice.value = true;
    }

    final host = ref.listenManual(
      hostNotificationPrefsProvider(target.hostId),
      (_, next) {
        if (next.value case final value?) {
          latest = value;
          recheck();
        }
      },
      fireImmediately: true,
    );
    final shell = ref.listenManual(
      terminalNotificationsNotifierProvider,
      (_, _) => recheck(),
    );
    _notices.add(notice);
    final bar = messenger.showSnackBar(_ViewableSnackBar(notice, snackBar));
    notice.close = bar.close;
    await bar.closed;
    host.close();
    shell.close();
    _notices.remove(notice);
    notice
      ..close = null
      ..dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Becomes true as soon as the user views what the push was about, even
/// while its snackbar is queued behind another message.
class _ViewableNotice extends ValueNotifier<bool> {
  _ViewableNotice(this.target) : super(false);

  final PushNavigationTarget target;
  VoidCallback? close;
}

class _ViewableSnackBar extends SnackBar {
  // ScaffoldMessenger reads the timeout fields from the outer SnackBar.
  _ViewableSnackBar(this.notice, this.bar, {super.key})
    : super(content: bar.content, persist: bar.persist);

  final _ViewableNotice notice;
  final SnackBar bar;

  @override
  SnackBar withAnimation(Animation<double> newAnimation, {Key? fallbackKey}) =>
      _ViewableSnackBar(
        notice,
        bar.withAnimation(newAnimation, fallbackKey: fallbackKey),
        key: fallbackKey,
      );

  @override
  State<SnackBar> createState() => _ViewableSnackBarState();
}

class _ViewableSnackBarState extends State<_ViewableSnackBar> {
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: widget.notice,
    child: widget.bar,
    builder: (context, viewed, child) {
      if (!viewed) return child!;
      // Flutter can only close the first snackbar in its queue. Once this
      // one is mounted it owns that slot. Keep it hidden while removing it.
      final notice = widget.notice;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(widget.notice, notice)) return;
        final close = notice.close;
        notice.close = null;
        close?.call();
      });
      return const SizedBox.shrink();
    },
  );
}
