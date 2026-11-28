import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../domain/models/host_notifications.dart';
import '../domain/services/auth_service.dart';
import '../domain/services/host_notification_prefs_reader.dart';
import '../domain/services/local_notification_service.dart';
import '../domain/services/push/push_event.dart';
import '../domain/services/push/push_messaging_gateway.dart';
import '../domain/services/push/push_notification_service.dart';
import '../domain/services/settings_service.dart';
import '../presentation/providers/push_page_focus.dart';
import 'notification_navigation.dart';
import 'router.dart';

final _terminalPathPattern = RegExp(r'^/terminal/(\d+)$');

/// Builds the terminal location a push notification tap opens.
///
/// A target that names a window opens that MonkeyMux session and selects the
/// window, which shows a native agent window as its chat. The URL carries the
/// host and connection ids, the MonkeyMux session name and the window id; it
/// stays inside the app's router and is never logged.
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
};

@immutable
class _PushTap {
  const _PushTap(this.target);

  final PushNavigationTarget? target;
}

/// Wires Firebase push messages to navigation and reports app visibility to
/// the push controller. Does nothing in builds without push support.
class PushNotificationBridge extends ConsumerStatefulWidget {
  /// Creates the bridge around [child].
  const PushNotificationBridge({required this.child, super.key});

  /// The app.
  final Widget child;

  @override
  ConsumerState<PushNotificationBridge> createState() =>
      _PushNotificationBridgeState();
}

class _PushNotificationBridgeState
    extends ConsumerState<PushNotificationBridge> {
  AppLifecycleListener? _lifecycle;
  StreamSubscription<PushRemoteMessage>? _foregroundMessages;
  StreamSubscription<PushRemoteMessage>? _openedMessages;
  StreamSubscription<String>? _localPushTaps;
  ProviderSubscription<AuthState>? _authSubscription;
  ProviderSubscription<GoRouter>? _routerSubscription;
  GoRouter? _router;
  LocalKey? _focusPage;
  ProviderSubscription<PushPageFocus?>? _focus;
  final _finishedNotices = <_FinishedTurnNotice>{};
  bool _active = false;
  bool _foreground = true;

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
    open: (tap) => openPushNotificationStack(
      router: ref.read(routerProvider),
      target: tap.target,
      notificationTapId: 'push-${DateTime.now().microsecondsSinceEpoch}',
    ),
  );

  @override
  void initState() {
    super.initState();
    if (!ref.read(pushNotificationsAvailableProvider)) return;
    _active = true;
    _lifecycle = AppLifecycleListener(onStateChange: _handleLifecycle);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground =
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    // Builds the controller, which loads settings and starts host sync.
    ref.read(pushNotificationControllerProvider);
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
    // The router is rebuilt on auth transitions, which happen while the app
    // starts. Following only the first one left presence on a discarded
    // router whose location stayed `/`, so no device ever reported watching
    // a terminal and hosts pushed alerts for the window on screen.
    _routerSubscription = ref.listenManual<GoRouter>(
      routerProvider,
      (previous, next) => _followRouter(next, report: previous != null),
      fireImmediately: true,
    );
    _authSubscription = ref.listenManual<AuthState>(
      authStateProvider,
      (_, _) => _navigation.flush(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _reportVisibility());
  }

  @override
  void dispose() {
    if (_active) {
      _lifecycle?.dispose();
      _routerSubscription?.close();
      _focus?.close();
      _router?.routerDelegate.removeListener(_reportVisibility);
      unawaited(_foregroundMessages?.cancel());
      unawaited(_openedMessages?.cancel());
      unawaited(_localPushTaps?.cancel());
      _authSubscription?.close();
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
    if (foreground == _foreground) return;
    _foreground = foreground;
    _reportVisibility();
    if (foreground) unawaited(_handleActivityPush());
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
    final focus = _focus?.read();
    final connectionId =
        (focus?.hostId == hostId ? focus?.connectionId : null) ??
        int.tryParse(route?.uri.queryParameters['connectionId'] ?? '');
    final controller = ref.read(pushNotificationControllerProvider.notifier)
      ..reportVisibility(
        foreground: _foreground,
        viewedHostId: _foreground ? hostId : null,
        viewedChat: _foreground && focus != null && focus.hostId == hostId
            ? pushNativeChat(focus.bridgeId, focus.acpSessionId)
            : null,
        viewedConnectionId: _foreground && hostId != null ? connectionId : null,
      );
    for (final notice in _finishedNotices) {
      if (_shouldSuppress(controller, notice.target)) {
        notice.value = true;
      }
    }
  }

  bool _shouldSuppress(
    PushNotificationController controller,
    PushNavigationTarget target,
  ) {
    final focus = _focus?.read();
    if (_foreground && focus != null && target.kind != PushEventKind.test) {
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
        return focus.sessionName == target.sessionName &&
            (focus.windowId == target.windowId ||
                target.kind == PushEventKind.alert);
      }
    }
    return target.bridgeId == null &&
        controller.shouldSuppressInForeground(target);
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
    if (!mounted) return;
    _navigation.add(_PushTap(target));
  }

  Future<void> _handleForegroundMessage(PushRemoteMessage message) async {
    if (message.encryptedPayload == null) return;
    final controller = ref.read(pushNotificationControllerProvider.notifier);
    final target = await controller.resolve(message);
    if (!mounted || target == null) return;
    if (_shouldSuppress(controller, target)) return;
    // A registration can lag a change to the host's kinds until the host is
    // reached again; what the user turned off does not show here either.
    final prefs = await ref.read(hostNotificationPrefsReaderProvider)(
      target.hostId,
    );
    if (!mounted) return;
    // The app-wide switch for program notifications turns them off for
    // every host, as it does for registrations.
    final effective = ref.read(terminalNotificationsNotifierProvider)
        ? prefs
        : prefs.withKind(
            HostNotificationKind.shellNotifications,
            enabled: false,
          );
    if (_shouldSuppress(controller, target) ||
        !pushKindAllowedByHost(
          target.kind,
          effective,
          alertCategories: target.alertCategories,
        )) {
      return;
    }
    final navigatorContext = ref
        .read(routerProvider)
        .routerDelegate
        .navigatorKey
        .currentContext;
    if (navigatorContext == null || !navigatorContext.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(navigatorContext);
    if (messenger == null) return;
    final notice = target.kind == PushEventKind.finished
        ? _FinishedTurnNotice(target)
        : null;
    final snackBar = SnackBar(
      content: Text(pushForegroundMessage(target.kind)),
      persist: notice == null ? null : false,
      action: target.kind == PushEventKind.test
          ? null
          : SnackBarAction(
              label: 'Open',
              onPressed: () => _navigation.add(_PushTap(target)),
            ),
    );
    if (notice == null) {
      messenger.showSnackBar(snackBar);
      return;
    }
    _finishedNotices.add(notice);
    final bar = messenger.showSnackBar(_FinishedTurnSnackBar(notice, snackBar));
    notice.close = bar.close;
    await bar.closed;
    _finishedNotices.remove(notice);
    notice
      ..close = null
      ..dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Becomes true as soon as the user views the turn, even while its snackbar
/// is queued behind another message.
class _FinishedTurnNotice extends ValueNotifier<bool> {
  _FinishedTurnNotice(this.target) : super(false);

  final PushNavigationTarget target;
  VoidCallback? close;
}

class _FinishedTurnSnackBar extends SnackBar {
  _FinishedTurnSnackBar(this.notice, this.bar, {super.key})
    : super(content: bar.content, persist: false);

  final _FinishedTurnNotice notice;
  final SnackBar bar;

  @override
  SnackBar withAnimation(Animation<double> newAnimation, {Key? fallbackKey}) =>
      _FinishedTurnSnackBar(
        notice,
        bar.withAnimation(newAnimation, fallbackKey: fallbackKey),
        key: fallbackKey,
      );

  @override
  State<SnackBar> createState() => _FinishedTurnSnackBarState();
}

class _FinishedTurnSnackBarState extends State<_FinishedTurnSnackBar> {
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
