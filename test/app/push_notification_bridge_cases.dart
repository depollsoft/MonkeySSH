import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/push_notification_bridge.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/swipe_snack_bar_messenger.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/agent_notification_privacy.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/push_page_focus.dart';
import 'package:notification_privacy/notification_privacy.dart';

class _TerminalNotifications extends TerminalNotificationsNotifier {
  _TerminalNotifications({required this.enabled});

  final bool enabled;

  @override
  bool build() => enabled;
}

/// Local notifications whose current Android activity was started by a tap
/// on [activityPayload].
class _ActivityNotifications extends LocalNotificationService {
  String? activityPayload;

  @override
  Future<String?> consumeLaunchPushPayload() async => null;

  @override
  Future<String?> currentActivityPushPayload() async => activityPayload;

  /// What the system's notification list holds.
  List<DeliveredNotification> delivered = [];
  final removed = <DeliveredNotification>[];
  int listings = 0;
  final reviewed = <AcpNotificationPayload>[];

  @override
  Future<void> requireAcpReview(AcpNotificationPayload payload) async {
    reviewed.add(payload);
  }

  @override
  Future<List<DeliveredNotification>> deliveredNotifications() async {
    listings++;
    return [...delivered];
  }

  /// What a newer notification replaced after it was listed.
  final replaced = <DeliveredNotification>{};

  @override
  Future<List<DeliveredNotification>> removeDeliveredNotifications(
    Iterable<DeliveredNotification> notifications,
  ) async {
    final gone = [
      for (final notification in notifications)
        if (!replaced.contains(notification)) notification,
    ];
    removed.addAll(gone);
    delivered.removeWhere(gone.contains);
    return gone;
  }
}

class _TestAuth extends AuthStateNotifier {
  _TestAuth({this.initiallyLocked = false});

  final bool initiallyLocked;

  @override
  AuthState build() =>
      initiallyLocked ? AuthState.locked : AuthState.notConfigured;
}

class _Gateway implements PushMessagingGateway {
  final messages = StreamController<PushRemoteMessage>.broadcast();
  final opened = StreamController<PushRemoteMessage>.broadcast();
  PushRemoteMessage? initial;

  Future<void> close() async {
    await messages.close();
    await opened.close();
  }

  @override
  Stream<PushRemoteMessage> get onMessage => messages.stream;

  @override
  Stream<PushRemoteMessage> get onMessageOpenedApp => opened.stream;

  @override
  Future<PushRemoteMessage?> getInitialMessage() async => initial;

  @override
  Stream<String> get onRegistered => const Stream<String>.empty();

  @override
  Future<void> unregisterInstallation() async {}

  @override
  Future<void> deleteInstallation() async {}

  @override
  Future<String?> registerInstallation() async => null;

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
  }) => throw UnimplementedError();

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> setAutoInitEnabled({required bool enabled}) async {}
}

class _Controller extends PushNotificationController {
  PushNavigationTarget? target;

  /// What each delivered push names, by its payload.
  final delivered = <String, PushNavigationTarget>{};

  @override
  Future<bool> carriesQuestionPreview(String payload) async =>
      payload == 'question';
  bool suppress = false;

  /// When set, the only targets on screen.
  Set<PushNavigationTarget>? suppressed;
  final visibility = <(bool, int?)>[];

  @override
  PushNotificationState build() =>
      const PushNotificationState(available: true, loaded: true);

  @override
  Future<PushNavigationTarget?> resolve(PushRemoteMessage message) async =>
      delivered[message.encryptedPayload] ?? target;

  @override
  bool shouldSuppressInForeground(PushNavigationTarget target) =>
      suppressed?.contains(target) ?? suppress;

  @override
  void reportVisibility({
    required bool foreground,
    int? viewedHostId,
    int? viewedConnectionId,
    PushNativeChat? viewedChat,
  }) {
    visibility.add((foreground, viewedHostId));
    connections.add(viewedConnectionId);
  }

  final connections = <int?>[];
}

const _message = PushRemoteMessage(data: {'v': '1', 'p': 'sealed'});

/// Terminal notifications the bridge reported as removed on view.
final _viewedTerminalNotifications = <TerminalNotificationPayload>[];

/// Notification taps whose terminal page was built. A real terminal starts
/// connecting when it is built, even if a later navigation replaces it.
final _terminalTaps = <String?>{};

GoRouter _router() => GoRouter(
  routes: [
    GoRoute(
      path: '/',
      builder: (context, state) =>
          Scaffold(body: Text('home ${state.uri.queryParameters['tab']}')),
    ),
    GoRoute(
      path: acpAgentChatRoutePath,
      builder: (_, _) => const Scaffold(body: Text('agent chat')),
    ),
    GoRoute(
      path: '/terminal/:hostId',
      builder: (context, state) {
        _terminalTaps.add(state.uri.queryParameters['notificationTap']);
        return Scaffold(body: Text('terminal ${state.uri}'));
      },
    ),
  ],
);

/// Stands in for the app's router provider, which builds a new router on
/// auth transitions.
class _RouterHolder extends Notifier<GoRouter> {
  @override
  GoRouter build() => _router();

  void rebuild() => state = _router();
}

final _routerHolder = NotifierProvider<_RouterHolder, GoRouter>(
  _RouterHolder.new,
);

Future<(_Gateway, _Controller, GoRouter)> _pump(
  WidgetTester tester, {
  bool available = true,
  bool initiallyLocked = false,
  SettingsService? settings,
  PushRemoteMessage? initial,
  PushNavigationTarget? target,
  HostNotificationPrefs prefs = const HostNotificationPrefs(),
  Future<HostNotificationPrefs> Function(int)? readPrefs,
  bool terminalNotifications = true,
  LocalNotificationService? notifications,
  Stream<MonkeyMuxSessionWindowState>? windowStates,
}) async {
  final gateway = _Gateway()..initial = initial;
  addTearDown(gateway.close);
  final controller = _Controller()..target = target;
  final router = _router();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (settings != null)
          settingsServiceProvider.overrideWithValue(settings),
        pushNotificationsAvailableProvider.overrideWithValue(available),
        pushMessagingGatewayProvider.overrideWithValue(gateway),
        pushNotificationControllerProvider.overrideWith(() => controller),
        routerProvider.overrideWithValue(router),
        authStateProvider.overrideWith(
          () => _TestAuth(initiallyLocked: initiallyLocked),
        ),
        hostNotificationPrefsReaderProvider.overrideWithValue(
          readPrefs ?? (_) async => prefs,
        ),
        terminalNotificationsNotifierProvider.overrideWith(
          () => _TerminalNotifications(enabled: terminalNotifications),
        ),
        if (notifications != null)
          localNotificationServiceProvider.overrideWithValue(notifications),
        if (windowStates != null)
          monkeyMuxSessionWindowStatesProvider.overrideWithValue(windowStates),
        terminalNotificationViewedHandlerProvider.overrideWithValue(
          _viewedTerminalNotifications.add,
        ),
      ],
      child: PushNotificationBridge(
        child: MaterialApp.router(
          routerConfig: router,
          builder: (_, child) => SwipeSnackBarMessenger(child: child!),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (gateway, controller, router);
}

/// Registers tests from push_notification_bridge_test.dart.
void registerAppPushNotificationBridgeTests() {
  group('push_notification_bridge', () {
    const target = PushNavigationTarget(
      hostId: 4,
      kind: PushEventKind.permission,
      sessionName: 'main',
      windowId: '@3',
      connectionId: 21,
    );

    test('the terminal location carries ids and the session name', () {
      final location = Uri.parse(
        buildPushNotificationTerminalLocation(target, notificationTapId: 't1'),
      );
      expect(location.path, '/terminal/4');
      expect(location.queryParameters, {
        'connectionId': '21',
        'tmuxSession': 'main',
        'tmuxWindow': '0',
        'tmuxWindowId': '@3',
        'notificationTap': 't1',
      });

      final hostOnly = Uri.parse(
        buildPushNotificationTerminalLocation(
          const PushNavigationTarget(hostId: 4, kind: PushEventKind.finished),
          notificationTapId: 't2',
        ),
      );
      expect(hostOnly.queryParameters, {'notificationTap': 't2'});

      final nativeTarget = Uri.parse(
        buildPushNotificationTerminalLocation(
          PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.finished,
            sessionName: 'main',
            windowId: '@3',
            bridgeId: '0123456789abcdef0123456789abcdef',
            acpSessionRef: 'a' * 64,
            connectionId: 21,
          ),
          notificationTapId: 't3',
        ),
      );
      expect(nativeTarget.queryParameters, {
        'connectionId': '21',
        'tmuxSession': 'main',
        'tmuxWindow': '0',
        'tmuxWindowId': '@3',
        'b': '0123456789abcdef0123456789abcdef',
        'sr': 'a' * 64,
        'notificationTap': 't3',
      });
    });

    test('native question tap only carries the exact review address', () {
      final location = Uri.parse(
        buildPushNotificationTerminalLocation(
          PushNavigationTarget(
            hostId: 6,
            kind: PushEventKind.input,
            sessionName: 'main',
            windowId: '@4',
            bridgeId: 'a' * 32,
            acpSessionRef: 'b' * 64,
            requestSequence: 42,
          ),
          notificationTapId: 'tap',
        ),
      );
      expect(location.path, '/terminal/6');
      expect(location.queryParameters, {
        'tmuxSession': 'main',
        'tmuxWindow': '0',
        'tmuxWindowId': '@4',
        'h': '6',
        'b': 'a' * 32,
        'sr': 'b' * 64,
        'acpReviewSequence': '42',
        'notificationTap': 'tap',
      });
    });

    testWidgets('without push support the bridge is inert', (tester) async {
      final (gateway, controller, _) = await _pump(tester, available: false);
      expect(gateway.messages.hasListener, isFalse);
      expect(gateway.opened.hasListener, isFalse);
      expect(controller.visibility, isEmpty);
    });

    testWidgets('a tap opens the host window above Connections', (
      tester,
    ) async {
      final (gateway, controller, router) = await _pump(tester, target: target);
      expect(controller.visibility.last, (true, null));

      gateway.opened.add(_message);
      await tester.pumpAndSettle();

      expect(find.textContaining('terminal /terminal/4?'), findsOneWidget);
      expect(router.state.uri.queryParameters['tmuxWindowId'], '@3');
      expect(controller.visibility.last, (true, 4));
      // The route names the connection, so presence is per connection.
      expect(controller.connections.last, 21);
      router.pop();
      await tester.pumpAndSettle();
      expect(find.text('home connections'), findsOneWidget);
    });

    testWidgets('a cold-start tap is routed once the app is ready', (
      tester,
    ) async {
      await _pump(tester, initial: _message, target: target);
      expect(find.textContaining('terminal /terminal/4?'), findsOneWidget);
    });

    testWidgets('a tap delivered as both initial and opened opens once', (
      tester,
    ) async {
      // When FCM started the process just before the tap, Android reports it
      // through getInitialMessage and onMessageOpenedApp. Opening it twice
      // built two terminals; the first was replaced but had already opened a
      // second connection to the host.
      _terminalTaps.clear();
      final (gateway, _, _) = await _pump(
        tester,
        initial: _message,
        target: target,
      );
      gateway.opened.add(_message);
      await tester.pumpAndSettle();
      expect(_terminalTaps, hasLength(1));

      // A different message is a different tap.
      gateway.opened.add(
        const PushRemoteMessage(data: {'v': '1', 'p': 'next'}),
      );
      await tester.pumpAndSettle();
      expect(_terminalTaps, hasLength(2));
      expect(find.textContaining('terminal /terminal/4?'), findsOneWidget);
    });

    testWidgets('watching follows the router the app rebuilds', (tester) async {
      final gateway = _Gateway();
      addTearDown(gateway.close);
      final controller = _Controller();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pushNotificationsAvailableProvider.overrideWithValue(true),
            pushMessagingGatewayProvider.overrideWithValue(gateway),
            pushNotificationControllerProvider.overrideWith(() => controller),
            routerProvider.overrideWith((ref) => ref.watch(_routerHolder)),
            authStateProvider.overrideWith(_TestAuth.new),
            hostNotificationPrefsReaderProvider.overrideWithValue(
              (_) async => const HostNotificationPrefs(),
            ),
          ],
          child: PushNotificationBridge(
            child: Consumer(
              builder: (context, ref, _) =>
                  MaterialApp.router(routerConfig: ref.watch(routerProvider)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Auth transitions while the app starts replace the router. A bridge
      // still listening to the first one never saw a terminal, so every host
      // was told no one was watching.
      final container = ProviderScope.containerOf(
        tester.element(find.byType(PushNotificationBridge)),
      );
      container.read(_routerHolder.notifier).rebuild();
      await tester.pumpAndSettle();
      unawaited(
        container.read(routerProvider).push('/terminal/4?connectionId=21'),
      );
      await tester.pumpAndSettle();

      expect(controller.visibility.last, (true, 4));
      expect(controller.connections.last, 21);
    });

    testWidgets('an unreadable tap opens Connections', (tester) async {
      final (gateway, _, _) = await _pump(tester);
      gateway.opened.add(_message);
      await tester.pumpAndSettle();
      expect(find.text('home connections'), findsOneWidget);
    });

    for (final kind in [
      PushEventKind.alert,
      PushEventKind.finished,
      PushEventKind.input,
    ]) {
      for (final obsolete in [true, false]) {
        testWidgets('stale focus check $kind obsolete=$obsolete', (
          tester,
        ) async {
          final visible = PushNavigationTarget(
            hostId: 4,
            kind: kind,
            sessionName: 'main',
            windowId: '@3',
            connectionId: 10,
            obsoleteConnections: obsolete ? {20} : {},
          );
          final (gateway, _, router) = await _pump(tester, target: visible);
          unawaited(router.push<void>('/terminal/4'));
          await tester.pumpAndSettle();
          final focus = ProviderScope.containerOf(
            tester.element(find.byType(PushNotificationBridge)),
          ).read(pushPageFocusProvider(router.state.pageKey).notifier);
          const details = (
            bridgeId: null,
            acpSessionId: null,
            route: null,
            hostId: 4,
            connectionId: 20,
            sessionName: 'main',
            windowId: '@3',
          );
          focus.report(details);
          await tester.pumpAndSettle();
          gateway.messages.add(_message);
          await tester.pumpAndSettle();
          expect(
            [
              pushFocusShowsTarget(details, visible),
              find.text(pushForegroundMessage(kind)).evaluate().isEmpty,
            ],
            [!obsolete, !obsolete],
            reason: 'only a matching destination should suppress a notice',
          );
        });
      }
    }

    for (final stale in [true, false]) {
      testWidgets('in-place tap with only a stale connection: $stale', (
        tester,
      ) async {
        final (gateway, _, router) = await _pump(
          tester,
          target: PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.input,
            sessionName: 'main',
            windowId: '@4',
            connectionId: stale ? null : 20,
            obsoleteConnections: stale ? {20} : {},
          ),
        );
        unawaited(router.push<void>('/terminal/4'));
        await tester.pumpAndSettle();
        var handled = 0;
        ProviderScope.containerOf(
              tester.element(find.byType(PushNotificationBridge)),
            )
            .read(pushPageFocusProvider(router.state.pageKey).notifier)
            .report(
              (
                hostId: 4,
                connectionId: 20,
                sessionName: 'main',
                windowId: '@3',
                bridgeId: null,
                acpSessionId: null,
                route: null,
              ),
              onOpen: (_) {
                handled++;
                return true;
              },
            );
        await tester.pumpAndSettle();
        gateway.messages.add(_message);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(handled, stale ? 0 : 1);
        final query = router.state.uri.queryParameters;
        expect(query['connectionId'], isNull);
        expect(query['tmuxWindowId'], stale ? '@4' : null);
      });
    }

    for (final same in [false, true]) {
      testWidgets('retained close after disconnect on same route=$same', (
        tester,
      ) async {
        NotificationEndpoint endpoint(int port) => (
          hostname: 'demo.example',
          port: port,
          username: 'dev',
          jumpHostId: null,
        );
        final states =
            StreamController<MonkeyMuxSessionWindowState>.broadcast();
        addTearDown(states.close);
        final (gateway, controller, _) = await _pump(
          tester,
          windowStates: states.stream,
        );
        final close = MonkeyMuxSessionWindowState(
          hostId: 4,
          sessionName: 'main',
          connectionId: 20,
          route: NotificationRoute([endpoint(same ? 22 : 2222)]),
          closedWindowIds: const {'@4'},
        );
        states.add(close);
        const local = AcpNotificationPayload(
          kind: AcpNotificationKind.input,
          hostId: 4,
          providerId: 'codex',
          bridgeId: 'bridge',
          acpSessionId: 'a',
          tmuxSessionName: 'main',
          tmuxWindowId: '@4',
          requestRef: '11111111-2222-4333-8444-555555555555',
        );
        expect(
          pushClosedStateMatchesLocalNotification(
            close,
            local.encode(),
            routeForRequest: (_) => NotificationRoute([endpoint(22)]),
          ),
          same,
        );
        expect(
          pushClosedStateMatchesLocalNotification(close, local.encode()),
          isTrue,
        );
        await tester.pumpAndSettle();
        // The resolver now only sees the new client. There are no live
        // obsolete connection IDs to exclude.
        controller.target = PushNavigationTarget(
          hostId: 4,
          kind: PushEventKind.input,
          sessionName: 'main',
          windowId: '@4',
          connectionId: 10,
          route: NotificationRoute.saved(4, {
            4: (
              endpoint: endpoint(22),
              sessionName: 'main',
              prefs: const HostNotificationPrefs(),
            ),
          }),
        );
        gateway.messages.add(_message);
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), same ? findsNothing : findsOneWidget);
      });
    }

    testWidgets('a late obsolete attachment cannot consume a cached push', (
      tester,
    ) async {
      NotificationRoute route(int port) => NotificationRoute([
        (
          hostname: 'demo.example',
          port: port,
          username: 'dev',
          jumpHostId: null,
        ),
      ]);
      final target = PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.input,
        sessionName: 'main',
        windowId: '@4',
        route: route(22),
      );
      final notifications = _ActivityNotifications()
        ..delivered = [const DeliveredNotification.remote('key', 'sealed')];
      addTearDown(notifications.dispose);
      final (gateway, controller, router) = await _pump(
        tester,
        notifications: notifications,
        target: target,
      );
      unawaited(router.push<void>('/terminal/4'));
      await tester.pumpAndSettle();
      final focus = ProviderScope.containerOf(
        tester.element(find.byType(PushNotificationBridge)),
      ).read(pushPageFocusProvider(router.state.pageKey).notifier);
      void show(int id, int port, String window) => focus.report((
        hostId: 4,
        connectionId: id,
        sessionName: 'main',
        windowId: window,
        route: route(port),
        bridgeId: null,
        acpSessionId: null,
      ), onOpen: (_) => true);
      show(10, 22, '@2');
      await tester.pumpAndSettle();
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(notifications.listings, greaterThan(0));
      controller.target = null; // Only the cached target can match from now on.
      show(20, 2222, '@4');
      await tester.pumpAndSettle();
      expect(focus.tryOpen(target), isFalse);
      expect(notifications.removed, isEmpty);
      expect(find.byType(SnackBar), findsOneWidget);
      show(30, 22, '@4');
      await tester.pumpAndSettle();
      expect(focus.tryOpen(target), isTrue);
      expect(notifications.removed, hasLength(1));
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('only current focus dismisses a delivered push and snackbar', (
      tester,
    ) async {
      final windowStates =
          StreamController<MonkeyMuxSessionWindowState>.broadcast();
      addTearDown(windowStates.close);
      final notifications = _ActivityNotifications()
        ..delivered = [const DeliveredNotification.remote('key', 'sealed')];
      addTearDown(notifications.dispose);
      final (gateway, _, router) = await _pump(
        tester,
        notifications: notifications,
        windowStates: windowStates.stream,
        target: const PushNavigationTarget(
          hostId: 4,
          kind: PushEventKind.input,
          sessionName: 'main',
          windowId: '@4',
          connectionId: 10,
          obsoleteConnections: {20},
        ),
      );
      unawaited(router.push<void>('/terminal/4'));
      await tester.pumpAndSettle();
      final focus = ProviderScope.containerOf(
        tester.element(find.byType(PushNotificationBridge)),
      ).read(pushPageFocusProvider(router.state.pageKey).notifier);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      windowStates.add(
        const MonkeyMuxSessionWindowState(
          hostId: 4,
          sessionName: 'main',
          connectionId: 20,
          closedWindowIds: {'@4'},
        ),
      );
      await tester.pumpAndSettle();
      for (final id in [20, 10]) {
        focus.report((
          hostId: 4,
          connectionId: id,
          sessionName: 'main',
          windowId: '@4',
          bridgeId: null,
          acpSessionId: null,
          route: null,
        ));
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), id == 20 ? findsOneWidget : findsNothing);
        expect(notifications.removed.length, id == 20 ? 0 : 1);
      }
    });

    testWidgets('a foreground push offers to open it', (tester) async {
      final (gateway, _, _) = await _pump(tester, target: target);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();

      expect(
        find.text(pushForegroundMessage(PushEventKind.permission)),
        findsOneWidget,
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.textContaining('terminal /terminal/4?'), findsOneWidget);
    });

    testWidgets('a foreground push of a kind the host turned off is dropped', (
      tester,
    ) async {
      final (gateway, _, _) = await _pump(
        tester,
        target: target,
        prefs: const HostNotificationPrefs(agentAttention: false),
      );
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a foreground program notification follows the app-wide '
        'switch', (tester) async {
      const notice = PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.alert,
        sessionName: 'main',
        windowId: '@3',
        alertCategories: {'notice'},
      );
      for (final enabled in [true, false]) {
        final (gateway, _, _) = await _pump(
          tester,
          target: notice,
          terminalNotifications: enabled,
        );
        gateway.messages.add(_message);
        await tester.pumpAndSettle();
        expect(
          find.byType(SnackBar),
          enabled ? findsOneWidget : findsNothing,
          reason: 'app-wide switch on: $enabled',
        );
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('a tap that started a new activity opens when it resumes', (
      tester,
    ) async {
      final notifications = _ActivityNotifications();
      await _pump(tester, target: target, notifications: notifications);
      expect(find.textContaining('terminal /terminal/4?'), findsNothing);

      notifications.activityPayload = 'sealed';
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('terminal /terminal/4?'), findsOneWidget);
    });

    testWidgets('a foreground push for what is on screen is dropped', (
      tester,
    ) async {
      final (gateway, controller, _) = await _pump(tester, target: target);
      controller.suppress = true;
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    const finished = PushNavigationTarget(
      hostId: 4,
      kind: PushEventKind.finished,
      sessionName: 'main',
      windowId: '@3',
    );

    testWidgets('switching windows dismisses the finished turn and drops '
        'a later delivery for the same window', (tester) async {
      final (gateway, controller, router) = await _pump(
        tester,
        target: finished,
      );
      unawaited(router.push<void>('/terminal/4'));
      await tester.pumpAndSettle();
      final focus =
          ProviderScope.containerOf(
            tester.element(find.byType(PushNotificationBridge)),
          ).read(pushPageFocusProvider(router.state.pageKey).notifier)..report((
            bridgeId: null,
            acpSessionId: null,
            route: null,
            hostId: 4,
            connectionId: 21,
            sessionName: 'main',
            windowId: '@2',
          ));
      await tester.pump();
      // This route did not carry the connection the terminal opened.
      expect(controller.connections.last, 21);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.text(pushForegroundMessage(finished.kind)), findsOneWidget);

      focus.report((
        bridgeId: null,
        acpSessionId: null,
        route: null,
        hostId: 4,
        connectionId: 21,
        sessionName: 'main',
        windowId: '@3',
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('only the native agent open in chat consumes its turn', (
      tester,
    ) async {
      const bridge = '0123456789abcdef0123456789abcdef';
      const native = PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.finished,
        bridgeId: bridge,
        acpSessionRef:
            '6b6e7f77762ce8de76562a75489f17bae1a9d6912ed777162e2b413884d75f66',
        sessionName: 'main',
        windowId: '@3',
      );
      final (gateway, controller, router) = await _pump(tester, target: native);
      unawaited(router.push<void>(acpAgentChatRoutePath));
      await tester.pumpAndSettle();
      final focus =
          ProviderScope.containerOf(
            tester.element(find.byType(PushNotificationBridge)),
          ).read(pushPageFocusProvider(router.state.pageKey).notifier)..report((
            hostId: 4,
            connectionId: null,
            bridgeId: bridge,
            acpSessionId: 'chat-a',
            route: null,
            sessionName: null,
            windowId: null,
          ));
      await tester.pump();
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      // A standalone chat never claims the attached terminal's active window.
      expect(controller.visibility.last, (true, null));
      controller.target = const PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.finished,
        bridgeId: bridge,
        acpSessionRef:
            '58689bbec408041ce90624f00c7c7e46be432fbdf0067683f00cec51bf25f682',
        sessionName: 'main',
        windowId: '@3',
      );
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.text(pushForegroundMessage(native.kind)), findsOneWidget);
      // Opening the sibling consumes its already-visible notification.
      focus.report((
        hostId: 4,
        connectionId: null,
        bridgeId: bridge,
        acpSessionId: 'chat-b',
        route: null,
        sessionName: null,
        windowId: null,
      ));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);

      // A preserved bridge may know only that some session finished.
      controller.target = const PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.finished,
        bridgeId: bridge,
        sessionName: 'main',
        windowId: '@3',
      );
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      expect(find.text(pushForegroundMessage(native.kind)), findsOneWidget);
    });

    testWidgets('viewing a queued turn leaves the current snackbar alone', (
      tester,
    ) async {
      final (gateway, controller, router) = await _pump(tester, target: target);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      controller.target = finished;
      gateway.messages.add(_message);
      await tester.pumpAndSettle();

      controller.suppressed = {finished};
      unawaited(router.push<void>('/terminal/4?connectionId=21'));
      await tester.pumpAndSettle();
      expect(find.text(pushForegroundMessage(target.kind)), findsOneWidget);

      router.pop();
      controller.suppressed = {};
      await tester.pumpAndSettle();
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold)))
          .hideCurrentSnackBar();
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('opening a window dismisses the request waiting in it', (
      tester,
    ) async {
      final (gateway, _, router) = await _pump(tester, target: target);
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      // A request does not expire on its own.
      await tester.pump(const Duration(seconds: 30));
      expect(find.text(pushForegroundMessage(target.kind)), findsOneWidget);

      unawaited(router.push<void>('/terminal/4'));
      await tester.pumpAndSettle();
      final focus = ProviderScope.containerOf(
        tester.element(find.byType(PushNotificationBridge)),
      ).read(pushPageFocusProvider(router.state.pageKey).notifier);
      for (final window in ['@2', '@3']) {
        expect(find.byType(SnackBar), findsOneWidget);
        focus.report((
          bridgeId: null,
          acpSessionId: null,
          route: null,
          hostId: 4,
          connectionId: 21,
          sessionName: 'main',
          windowId: window,
        ));
        await tester.pumpAndSettle();
      }
      expect(find.byType(SnackBar), findsNothing);
    });

    group('delivered notifications', () {
      const bridge = '0123456789abcdef0123456789abcdef';
      final bell = DeliveredNotification.local(
        1,
        payload: const TmuxAlertNotificationPayload(
          hostId: 4,
          connectionId: 21,
          tmuxSessionName: 'main',
          windowIndex: 2,
          windowId: '@3',
        ).encode(),
      );
      final otherBell = DeliveredNotification.local(
        2,
        payload: const TmuxAlertNotificationPayload(
          hostId: 4,
          connectionId: 21,
          tmuxSessionName: 'main',
          windowIndex: 1,
          windowId: '@2',
        ).encode(),
      );
      // Raised over another connection to the same session.
      const programNotice = TerminalNotificationPayload(
        hostId: 4,
        connectionId: 22,
        notificationIdentifier: 'build',
        tmuxSessionName: 'main',
        tmuxWindowIndex: 2,
        tmuxWindowId: '@3',
      );
      final program = DeliveredNotification.local(
        6,
        payload: programNotice.encode(),
      );
      final chat = DeliveredNotification.local(
        3,
        payload: const AcpNotificationPayload(
          kind: AcpNotificationKind.completion,
          hostId: 4,
          providerId: 'claude',
          bridgeId: bridge,
          acpSessionId: 'chat-a',
        ).encode(),
      );
      const push = DeliveredNotification.remote('collapse-a', 'sealed-a');
      const otherPush = DeliveredNotification.local(5, pushPayload: 'sealed-b');
      const unreadable = DeliveredNotification.remote('collapse-c', 'sealed-c');
      const otherWindow = PushNavigationTarget(
        hostId: 4,
        kind: PushEventKind.finished,
        sessionName: 'main',
        windowId: '@2',
      );

      Future<(_ActivityNotifications, PushPageFocusNotifier)> open(
        WidgetTester tester, {
        bool available = true,
      }) async {
        final notifications = _ActivityNotifications()
          ..delivered = [
            bell,
            program,
            otherBell,
            chat,
            push,
            otherPush,
            unreadable,
          ];
        addTearDown(notifications.dispose);
        _viewedTerminalNotifications.clear();
        final (_, controller, router) = await _pump(
          tester,
          available: available,
          notifications: notifications,
        );
        controller.delivered.addAll({
          'sealed-a': target,
          'sealed-b': otherWindow,
        });
        unawaited(router.push<void>('/terminal/4'));
        await tester.pumpAndSettle();
        return (
          notifications,
          ProviderScope.containerOf(
            tester.element(find.byType(PushNotificationBridge)),
          ).read(pushPageFocusProvider(router.state.pageKey).notifier),
        );
      }

      PushPageFocus viewing(String window, {String? chat}) => (
        hostId: 4,
        connectionId: 21,
        sessionName: 'main',
        windowId: window,
        bridgeId: chat == null ? null : bridge,
        acpSessionId: chat,
        route: null,
      );

      for (final (initiallyLocked, available) in [
        (false, false),
        (true, false),
        (false, true),
        (true, true),
      ]) {
        testWidgets(
          'app lock redacts old questions, push = $available, locked at start = $initiallyLocked',
          (tester) async {
            final notifications = _ActivityNotifications();
            addTearDown(notifications.dispose);
            const input = AcpNotificationPayload(
              kind: AcpNotificationKind.input,
              hostId: 4,
              providerId: 'claude',
              bridgeId: bridge,
              acpSessionId: 'chat-a',
              requestRef: '11111111-2222-4333-8444-555555555555',
            );
            const remote = DeliveredNotification.remote('previous', 'question');
            notifications.delivered = [
              if (available) remote,
              DeliveredNotification.local(21, payload: input.encode()),
              chat,
              bell,
            ];
            final (gateway, controller, _) = await _pump(
              tester,
              available: available,
              initiallyLocked: initiallyLocked,
              notifications: notifications,
            );
            if (!initiallyLocked) {
              final container = ProviderScope.containerOf(
                tester.element(find.byType(PushNotificationBridge)),
              );
              container.read(authStateProvider.notifier).lockForAutoLock();
            }
            await tester.pumpAndSettle();
            expect(notifications.reviewed.single.encode(), input.encode());
            expect(notifications.removed, [if (available) remote]);
            expect(gateway.messages.hasListener, available);
            expect(gateway.opened.hasListener, available);
            if (!available) expect(controller.visibility, isEmpty);
          },
          variant: const TargetPlatformVariant({
            TargetPlatform.android,
            TargetPlatform.iOS,
          }),
        );
      }

      for (final (available, replaced) in [
        (false, false),
        (true, false),
        (true, true),
      ]) {
        testWidgets(
          'revocation redacts local questions and removes only visible previews, push = $available, replaced = $replaced',
          (tester) async {
            final notifications = _ActivityNotifications();
            addTearDown(notifications.dispose);
            String? stored = 'v1:aaaaaaaa-2222-4333-8444-555555555555:1';
            final messenger =
                TestDefaultBinaryMessengerBinding
                    .instance
                    .defaultBinaryMessenger
                  ..setMockMethodCallHandler(notificationPrivacyChannel, (
                    call,
                  ) async {
                    if (call.method == 'read') return stored;
                    if (call.method == 'disable') stored = null;
                    return true;
                  });
            addTearDown(
              () => messenger.setMockMethodCallHandler(
                notificationPrivacyChannel,
                null,
              ),
            );
            const input = AcpNotificationPayload(
              kind: AcpNotificationKind.input,
              hostId: 4,
              providerId: 'claude',
              bridgeId: bridge,
              acpSessionId: 'chat-a',
              requestRef: '11111111-2222-4333-8444-555555555555',
            );
            final db = AppDatabase.forTesting(NativeDatabase.memory());
            final settings = SettingsService(db);
            await tester.runAsync(settings.preload);
            addTearDown(db.close);
            final (gateway, _, _) = await _pump(
              tester,
              settings: settings,
              available: available,
              notifications: notifications,
            );
            final privacy = ProviderScope.containerOf(
              tester.element(find.byType(PushNotificationBridge)),
            ).read(agentAlertOptionsProvider.notifier);
            await privacy.refresh();
            final visible = defaultTargetPlatform == TargetPlatform.iOS
                ? const DeliveredNotification.remote('original', 'question')
                : const DeliveredNotification.local(
                    42,
                    pushPayload: 'question',
                  );
            const generic = DeliveredNotification.remote('generic', 'private');
            const unrelated = DeliveredNotification.local(
              12,
              pushPayload: 'finished',
            );
            final question = DeliveredNotification.local(
              21,
              payload: input.encode(),
            );
            notifications.delivered = [
              question,
              chat,
              bell,
              if (available) visible,
              generic,
              unrelated,
            ];
            if (replaced) notifications.replaced.add(visible);
            await privacy.revoke();
            await tester.pumpAndSettle();
            expect(notifications.reviewed.single.encode(), input.encode());
            expect(gateway.messages.hasListener, available);
            expect(gateway.opened.hasListener, available);
            expect(notifications.delivered, [
              question,
              chat,
              bell,
              if (replaced) visible,
              generic,
              unrelated,
            ]);
            expect(stored, isNull);
          },
          variant: const TargetPlatformVariant({
            TargetPlatform.iOS,
            TargetPlatform.android,
          }),
        );
      }

      testWidgets('opening a window removes what was delivered for it', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester);
        // No page has said what it shows yet.
        expect(notifications.removed, isEmpty);

        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.removed, [bell, program, push]);
        // Its program is told it no longer shows.
        expect(_viewedTerminalNotifications, [programNotice]);

        // A rebuild of the same page lists nothing again.
        final listings = notifications.listings;
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.listings, listings);

        focus.report(viewing('@2'));
        await tester.pumpAndSettle();
        expect(notifications.removed, [
          bell,
          program,
          push,
          otherBell,
          otherPush,
        ]);

        // The chat's own notification goes when that chat is on screen.
        focus.report(viewing('@2', chat: 'chat-b'));
        await tester.pumpAndSettle();
        expect(notifications.removed, hasLength(5));
        focus.report(viewing('@2', chat: 'chat-a'));
        await tester.pumpAndSettle();
        expect(notifications.removed.last, chat);
        expect(notifications.delivered, [unreadable]);
      });

      testWidgets('a chat does not show the terminal under it', (tester) async {
        final (notifications, focus) = await open(tester);
        focus.report(viewing('@3', chat: 'chat-b'));
        await tester.pumpAndSettle();
        expect(notifications.removed, isEmpty);
      });

      testWidgets('a replaced program notification keeps its expiry', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester);
        notifications.replaced.add(program);
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.removed, [bell, push]);
        expect(_viewedTerminalNotifications, isEmpty);
      });

      testWidgets('a push that could not be read is tried again', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester);
        final controller = ProviderScope.containerOf(
          tester.element(find.byType(PushNotificationBridge)),
        ).read(pushNotificationControllerProvider.notifier) as _Controller;
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.delivered, contains(unreadable));

        // The keychain or the host list was only out of reach.
        controller.delivered['sealed-c'] = target;
        focus.report(viewing('@2'));
        await tester.pumpAndSettle();
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.removed.last, unreadable);
      });

      testWidgets('returning from a system overlay lists them again', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester);
        notifications.delivered = [];
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pumpAndSettle();
        notifications.delivered = [bell, otherBell];
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(notifications.removed, [bell]);
      });

      testWidgets('coming back to the app removes what arrived meanwhile', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester);
        notifications.delivered = [];
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        // Nothing is removed while the window is not on screen.
        notifications.delivered = [bell, push, otherPush];
        focus.report(viewing('@2'));
        await tester.pumpAndSettle();
        expect(notifications.removed, isEmpty);
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();

        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pumpAndSettle();
        expect(notifications.removed, [bell, push]);
      });

      testWidgets('leaving the terminal removes nothing', (tester) async {
        final (notifications, focus) = await open(tester);
        focus.report(viewing('@2'));
        await tester.pumpAndSettle();
        notifications.removed.clear();
        final router = ProviderScope.containerOf(
          tester.element(find.byType(PushNotificationBridge)),
        ).read(routerProvider)..pop();
        await tester.pumpAndSettle();
        expect(router.state.uri.path, '/');
        expect(notifications.removed, isEmpty);
      });

      testWidgets('a build without push removes the app\'s own', (
        tester,
      ) async {
        final (notifications, focus) = await open(tester, available: false);
        focus.report(viewing('@3'));
        await tester.pumpAndSettle();
        expect(notifications.removed, [bell, program]);
      });

      testWidgets(
        'closing a MonkeyMux window removes its delivered notifications and snackbars',
        (tester) async {
          final windowStates =
              StreamController<MonkeyMuxSessionWindowState>.broadcast();
          addTearDown(windowStates.close);
          final notifications = _ActivityNotifications()
            ..delivered = [
              bell,
              program,
              otherBell,
              chat,
              push,
              otherPush,
              unreadable,
            ];
          addTearDown(notifications.dispose);
          final (gateway, controller, _) = await _pump(
            tester,
            notifications: notifications,
            windowStates: windowStates.stream,
          );
          controller.delivered.addAll({
            'sealed-a': target,
            'sealed-b': otherWindow,
          });
          // Show a foreground snackbar for @3 while on Connections.
          gateway.messages.add(
            const PushRemoteMessage(data: {'v': '1', 'p': 'sealed-a'}),
          );
          await tester.pumpAndSettle();
          expect(find.byType(SnackBar), findsOneWidget);

          // Closing @3 (with native bridge) clears its push, local bell,
          // program notice, native chat notification, and foreground snackbar
          // even though the user never opened @3.
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              closedWindowIds: {'@3'},
              closedBridgeIds: {bridge},
            ),
          );
          await tester.pumpAndSettle();
          expect(notifications.removed, [bell, program, chat, push]);
          expect(find.byType(SnackBar), findsNothing);
          // @2 and unreadable notifications stay.
          expect(notifications.delivered, [otherBell, otherPush, unreadable]);

          // An authoritative live window list that no longer contains @2 also
          // clears stale notifications for @2.
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              liveWindowIds: {'@1'},
            ),
          );
          await tester.pumpAndSettle();
          expect(notifications.removed, [
            bell,
            program,
            chat,
            push,
            otherBell,
            otherPush,
          ]);
          expect(notifications.delivered, [unreadable]);
        },
      );

      testWidgets(
        'a foreground clear push removes matching notifications without showing a snackbar',
        (tester) async {
          final notifications = _ActivityNotifications()
            ..delivered = [bell, push, otherPush];
          addTearDown(notifications.dispose);
          final (gateway, controller, _) = await _pump(
            tester,
            notifications: notifications,
          );
          final olderTarget = PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.permission,
            sessionName: 'main',
            windowId: '@3',
            timestamp: DateTime.fromMillisecondsSinceEpoch(100000, isUtc: true),
          );
          final newerTarget = PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.finished,
            sessionName: 'main',
            windowId: '@2',
            timestamp: DateTime.fromMillisecondsSinceEpoch(200000, isUtc: true),
          );
          controller.delivered.addAll({
            'sealed-a': olderTarget,
            'sealed-b': newerTarget,
            'sealed-clear': PushNavigationTarget(
              hostId: 4,
              kind: PushEventKind.clear,
              sessionName: 'main',
              windowId: '@3',
              timestamp: DateTime.fromMillisecondsSinceEpoch(
                150000,
                isUtc: true,
              ),
            ),
          });
          gateway.messages.add(
            const PushRemoteMessage(data: {'v': '1', 'p': 'sealed-a'}),
          );
          await tester.pumpAndSettle();
          expect(find.byType(SnackBar), findsOneWidget);

          gateway.messages.add(
            const PushRemoteMessage(data: {'v': '1', 'p': 'sealed-clear'}),
          );
          await tester.pumpAndSettle();
          expect(find.byType(SnackBar), findsNothing);
          expect(notifications.removed, [bell, push]);
          expect(notifications.delivered, [otherPush]);
        },
      );

      testWidgets(
        'a build without push clears local notifications when a window closes',
        (tester) async {
          final windowStates =
              StreamController<MonkeyMuxSessionWindowState>.broadcast();
          addTearDown(windowStates.close);
          final notifications = _ActivityNotifications()
            ..delivered = [bell, otherBell];
          addTearDown(notifications.dispose);
          await _pump(
            tester,
            available: false,
            notifications: notifications,
            windowStates: windowStates.stream,
          );
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              closedWindowIds: {'@3'},
            ),
          );
          await tester.pumpAndSettle();
          expect(notifications.removed, [bell]);
          expect(notifications.delivered, [otherBell]);
        },
      );

      testWidgets(
        'closing a window while awaiting preferences suppresses the foreground snackbar',
        (tester) async {
          final windowStates =
              StreamController<MonkeyMuxSessionWindowState>.broadcast();
          addTearDown(windowStates.close);
          final read = Completer<HostNotificationPrefs>();
          final (gateway, controller, _) = await _pump(
            tester,
            target: target,
            readPrefs: (_) => read.future,
            windowStates: windowStates.stream,
          );
          gateway.messages.add(_message);
          await tester.pump();
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              closedWindowIds: {'@3'},
            ),
          );
          await tester.pump();
          read.complete(const HostNotificationPrefs());
          await tester.pumpAndSettle();
          expect(find.byType(SnackBar), findsNothing);

          // Reconnecting with only @1 keeps @3 closed, and a subsequent
          // live-set addition that reuses @3 prunes the old close so new
          // alerts for @3 show again.
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              liveWindowIds: {'@1'},
            ),
          );
          await tester.pump();
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              liveWindowIds: {'@1', '@3'},
            ),
          );
          await tester.pump();
          controller.target = const PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.finished,
            sessionName: 'main',
            windowId: '@3',
          );
          gateway.messages.add(_message);
          await tester.pumpAndSettle();
          expect(find.byType(SnackBar), findsOneWidget);
        },
      );

      testWidgets(
        'reconnect authoritative window list clears stale local ACP notifications carrying window identity',
        (tester) async {
          final windowStates =
              StreamController<MonkeyMuxSessionWindowState>.broadcast();
          addTearDown(windowStates.close);
          final staleChat = DeliveredNotification.local(
            9,
            payload: const AcpNotificationPayload(
              kind: AcpNotificationKind.completion,
              hostId: 4,
              providerId: 'claude',
              bridgeId: bridge,
              acpSessionId: 'chat-a',
              tmuxSessionName: 'main',
              tmuxWindowId: '@3',
            ).encode(),
          );
          final liveChat = DeliveredNotification.local(
            10,
            payload: const AcpNotificationPayload(
              kind: AcpNotificationKind.completion,
              hostId: 4,
              providerId: 'claude',
              bridgeId: 'fedcba9876543210fedcba9876543210',
              acpSessionId: 'chat-b',
              tmuxSessionName: 'main',
              tmuxWindowId: '@1',
            ).encode(),
          );
          final notifications = _ActivityNotifications()
            ..delivered = [staleChat, liveChat];
          addTearDown(notifications.dispose);
          await _pump(
            tester,
            notifications: notifications,
            windowStates: windowStates.stream,
          );
          windowStates.add(
            const MonkeyMuxSessionWindowState(
              hostId: 4,
              sessionName: 'main',
              liveWindowIds: {'@1'},
            ),
          );
          await tester.pumpAndSettle();
          expect(notifications.removed, [staleChat]);
          expect(notifications.delivered, [liveChat]);
        },
      );
    });

    test('a page shows only its own notifications', () {
      const PushPageFocus window = (
        hostId: 4,
        connectionId: 21,
        sessionName: 'main',
        windowId: '@3',
        bridgeId: null,
        acpSessionId: null,
        route: null,
      );
      const PushPageFocus shell = (
        hostId: 4,
        connectionId: 21,
        sessionName: null,
        windowId: null,
        bridgeId: null,
        acpSessionId: null,
        route: null,
      );
      String notice({
        int connection = 21,
        String? session = 'main',
        String? id = '@3',
      }) => TerminalNotificationPayload(
        hostId: 4,
        connectionId: connection,
        tmuxSessionName: session,
        tmuxWindowIndex: session == null ? null : 2,
        tmuxWindowId: id,
      ).encode();

      expect(pushFocusShowsLocalNotification(window, notice()), isTrue);
      expect(
        pushFocusShowsLocalNotification(window, notice(id: '@2')),
        isFalse,
      );
      // Another connection to the session shows the same window.
      expect(
        pushFocusShowsLocalNotification(window, notice(connection: 22)),
        isTrue,
      );
      expect(
        pushFocusShowsLocalNotification(
          shell,
          notice(connection: 22, session: null, id: null),
        ),
        isFalse,
      );
      expect(
        pushFocusShowsLocalNotification(
          window,
          notice(session: null, id: null),
        ),
        isFalse,
      );
      expect(
        pushFocusShowsLocalNotification(window, notice(session: 'other')),
        isFalse,
      );
      // A plain shell shows its connection's notifications; a tmux page does
      // not say which window it shows.
      expect(
        pushFocusShowsLocalNotification(shell, notice(session: null, id: null)),
        isTrue,
      );
      expect(pushFocusShowsLocalNotification(shell, notice()), isFalse);
      expect(pushFocusShowsLocalNotification(shell, notice(id: null)), isFalse);
      expect(
        pushFocusShowsLocalNotification(
          shell,
          const TmuxAlertNotificationPayload(
            hostId: 4,
            connectionId: 21,
            tmuxSessionName: 'main',
            windowIndex: 2,
          ).encode(),
        ),
        isFalse,
      );
      expect(pushFocusShowsLocalNotification(window, 'not json'), isFalse);

      // A session alert from another window is not what the page shows.
      expect(
        pushFocusShowsTarget(
          window,
          const PushNavigationTarget(
            hostId: 4,
            kind: PushEventKind.alert,
            sessionName: 'main',
            windowId: '@2',
          ),
        ),
        isFalse,
      );
      expect(
        pushFocusShowsTarget(
          window,
          const PushNavigationTarget(hostId: 4, kind: PushEventKind.test),
        ),
        isFalse,
      );
    });

    testWidgets('switching during a host preference read drops the push', (
      tester,
    ) async {
      final read = Completer<HostNotificationPrefs>();
      final (gateway, controller, _) = await _pump(
        tester,
        target: finished,
        readPrefs: (_) => read.future,
      );
      gateway.messages.add(_message);
      await tester.pump();
      controller.suppress = true;
      read.complete(const HostNotificationPrefs());
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('backgrounding reports the app as not watching', (
      tester,
    ) async {
      final (_, controller, _) = await _pump(tester, target: target);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(controller.visibility.last, (false, null));
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(controller.visibility.last.$1, isTrue);
    });
  });
}
