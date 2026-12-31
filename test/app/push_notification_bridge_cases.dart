import 'dart:async';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/notification_navigation.dart';
import 'package:monkeyssh/app/push_notification_bridge.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/swipe_snack_bar_messenger.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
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
  Completer<void>? listingGate;

  @override
  Future<List<DeliveredNotification>> deliveredNotifications() async {
    listings++;
    if (listingGate case final gate?) await gate.future;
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

class _UnlockedAuth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.notConfigured;
}

class _LockedAuth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.locked;

  void unlockForTest() => state = AuthState.unlocked;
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
  Future<void> unregisterInstallation({bool forRepair = false}) async {}

  @override
  Future<void> deleteInstallation() async {}

  @override
  Future<bool> hasPermission() async => false;

  @override
  Future<String?> registerInstallation() async => null;

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
    String? liveActivityToken,
  }) => throw UnimplementedError();

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<void> setAutoInitEnabled({required bool enabled}) async {}
}

class _Controller extends PushNotificationController {
  PushNavigationTarget? target;
  Completer<void>? resolveGate;

  /// What each delivered push names, by its payload.
  final delivered = <String, PushNavigationTarget>{};
  bool suppress = false;

  /// When set, the only targets on screen.
  Set<PushNavigationTarget>? suppressed;
  final visibility = <(bool, int?)>[];

  @override
  PushNotificationState build() =>
      const PushNotificationState(available: true, loaded: true);

  @override
  Future<PushNavigationTarget?> resolve(PushRemoteMessage message) async {
    if (resolveGate case final gate?) await gate.future;
    return delivered[message.encryptedPayload] ?? target;
  }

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
    chats.add(viewedChat);
  }

  final connections = <int?>[];
  final chats = <PushNativeChat?>[];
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
  _LockedAuth? lockedAuth,
  PushRemoteMessage? initial,
  PushNavigationTarget? target,
  HostNotificationPrefs prefs = const HostNotificationPrefs(),
  Future<HostNotificationPrefs> Function(int)? readPrefs,
  Stream<HostNotificationPrefs> Function(int)? watchPrefs,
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
        pushNotificationsAvailableProvider.overrideWithValue(available),
        pushMessagingGatewayProvider.overrideWithValue(gateway),
        pushNotificationControllerProvider.overrideWith(() => controller),
        routerProvider.overrideWithValue(router),
        authStateProvider.overrideWith(() => lockedAuth ?? _UnlockedAuth()),
        hostNotificationPrefsReaderProvider.overrideWithValue(
          readPrefs ?? (_) async => prefs,
        ),
        hostNotificationPrefsProvider.overrideWith(
          (ref, id) => watchPrefs?.call(id) ?? Stream.value(prefs),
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

    final sealedDigest = sha256.convert('sealed'.codeUnits).toString();

    Future<void> tapActivity(WidgetTester tester, String path) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.navigation.name,
        SystemChannels.navigation.codec.encodeMethodCall(
          MethodCall('pushRouteInformation', <String, Object?>{
            'location': 'monkeyssh://activity/$path',
            'state': null,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'a local waiting Live Activity opens Connections after unlock without push',
      (tester) async {
        final auth = _LockedAuth();
        final (gateway, _, router) = await _pump(
          tester,
          available: false,
          lockedAuth: auth,
        );
        await tapActivity(tester, 'waiting');
        expect(find.text('home null'), findsOneWidget);
        auth.unlockForTest();
        await tester.pumpAndSettle();
        expect(find.text('home connections'), findsOneWidget);
        expect(router.state.extra, WaitingNavigation.openSingle);
        expect(gateway.messages.hasListener, isFalse);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('unlock waits for the newest Live Activity lookup', (
      tester,
    ) async {
      final auth = _LockedAuth();
      final gate = Completer<void>();
      final notifications = _ActivityNotifications()..listingGate = gate;
      final (_, _, router) = await _pump(
        tester,
        lockedAuth: auth,
        notifications: notifications,
      );
      await tapActivity(tester, 'waiting');
      await tapActivity(tester, 'waiting/$sealedDigest');
      auth.unlockForTest();
      await tester.pumpAndSettle();
      expect(router.state.uri.toString(), '/');
      gate.complete();
      await tester.pumpAndSettle();
      expect(router.state.extra, WaitingNavigation.showList);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'a cancelled Live Activity lookup leaves the same alert tappable',
      (tester) async {
        final notifications = _ActivityNotifications()
          ..delivered = [
            const DeliveredNotification.remote('collapse', 'sealed'),
          ];
        final (_, controller, router) = await _pump(
          tester,
          target: target,
          notifications: notifications,
        );
        final gate = controller.resolveGate = Completer<void>();
        await tapActivity(tester, sealedDigest);
        await tapActivity(tester, 'waiting');
        gate.complete();
        await tester.pumpAndSettle();
        expect(router.state.extra, WaitingNavigation.openSingle);
        await tapActivity(tester, sealedDigest);
        expect(router.state.uri.queryParameters['tmuxWindowId'], '@3');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'a question Live Activity falls back to Connections after the alert is dismissed',
      (tester) async {
        final (_, _, router) = await _pump(
          tester,
          target: target,
          notifications: _ActivityNotifications(),
        );
        await tapActivity(tester, 'waiting/$sealedDigest');
        expect(router.state.uri.queryParameters['tab'], 'connections');
        expect(router.state.extra, WaitingNavigation.showList);
        expect(router.canPop(), isFalse);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('a Live Activity cannot pick a fork from a bridge alone', (
      tester,
    ) async {
      final notifications = _ActivityNotifications()
        ..delivered = [
          const DeliveredNotification.remote('collapse', 'sealed'),
        ];
      final (_, _, router) = await _pump(
        tester,
        target: const PushNavigationTarget(
          hostId: 4,
          kind: PushEventKind.input,
          bridgeId: '0123456789abcdef0123456789abcdef',
        ),
        notifications: notifications,
      );
      await tapActivity(tester, 'waiting/$sealedDigest');
      expect(router.state.extra, WaitingNavigation.showList);
      expect(router.canPop(), isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'a question Live Activity opens its delivered chat above Connections',
      (tester) async {
        final notifications = _ActivityNotifications()
          ..delivered = [
            const DeliveredNotification.remote('collapse', 'sealed'),
          ];
        final chat = PushNavigationTarget(
          hostId: 4,
          kind: PushEventKind.input,
          bridgeId: '0123456789abcdef0123456789abcdef',
          acpSessionRef: 'a' * 64,
          connectionId: 21,
        );
        final (_, _, router) = await _pump(
          tester,
          target: chat,
          notifications: notifications,
        );
        await tapActivity(tester, 'waiting/$sealedDigest?hostId=42');
        expect(router.state.uri.toString(), '/');
        await tapActivity(tester, 'waiting/$sealedDigest');
        expect(router.state.uri.queryParameters['b'], chat.bridgeId);
        expect(router.state.uri.queryParameters['sr'], chat.acpSessionRef);
        router.pop();
        await tester.pumpAndSettle();
        expect(find.text('home connections'), findsOneWidget);
        await tapActivity(tester, 'waiting/$sealedDigest');
        expect(router.state.uri.queryParameters['sr'], chat.acpSessionRef);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('a Live Activity opens only a matching delivered push', (
      tester,
    ) async {
      final notifications = _ActivityNotifications()
        ..delivered = [
          const DeliveredNotification.remote('collapse', 'sealed'),
        ];
      final (_, _, router) = await _pump(
        tester,
        target: target,
        notifications: notifications,
      );
      await tapActivity(
        tester,
        sha256.convert('no-longer-delivered'.codeUnits).toString(),
      );
      expect(router.state.uri.toString(), '/');
      await tapActivity(tester, sealedDigest);
      expect(router.state.uri.queryParameters['tmuxWindowId'], '@3');
      expect(router.state.uri.queryParameters['connectionId'], '21');
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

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
            authStateProvider.overrideWith(_UnlockedAuth.new),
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
      hostId: 42,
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
      unawaited(router.push<void>('/terminal/42'));
      await tester.pumpAndSettle();
      final focus =
          ProviderScope.containerOf(
            tester.element(find.byType(PushNotificationBridge)),
          ).read(pushPageFocusProvider(router.state.pageKey).notifier)..report((
            bridgeId: null,
            acpSessionId: null,
            hostId: 42,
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
        hostId: 42,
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

    testWidgets('a pending native link does not claim terminal presence', (
      tester,
    ) async {
      final (_, controller, router) = await _pump(tester);
      unawaited(
        router.push<void>(
          '/terminal/4?connectionId=21&b=0123456789abcdef0123456789abcdef',
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.visibility.last, (true, null));
      expect(controller.connections.last, isNull);
    });

    testWidgets(
      'an embedded chat reports its own presence and leaves the shared terminal alert visible',
      (tester) async {
        const alert = PushNavigationTarget(
          hostId: 4,
          kind: PushEventKind.alert,
          sessionName: 'main',
          windowId: '@3',
        );
        final (gateway, controller, router) = await _pump(
          tester,
          target: alert,
        );
        unawaited(router.push<void>('/terminal/4?connectionId=21'));
        await tester.pumpAndSettle();
        final focus = ProviderScope.containerOf(
          tester.element(find.byType(PushNotificationBridge)),
        ).read(pushPageFocusProvider(router.state.pageKey).notifier);
        const bridge = '0123456789abcdef0123456789abcdef';
        PushPageFocus viewing(String? id) => (
          hostId: 4,
          connectionId: 21,
          sessionName: 'main',
          windowId: '@3',
          bridgeId: id == null ? null : bridge,
          acpSessionId: id,
        );
        focus.report(viewing(''));
        await tester.pump();
        expect(controller.connections.last, isNull);
        expect(controller.visibility.last, (true, null));
        focus.report(viewing('chat-a'));
        await tester.pump();
        expect(controller.chats.last, pushNativeChat(bridge, 'chat-a'));
        expect(controller.connections.last, 21);
        final slot = buildWindowNotificationId(4, 'main', '@3');
        final owner = Object();
        windowNotificationSlots.claim(slot, owner);
        addTearDown(windowNotificationSlots.clear);
        gateway.messages.add(_message);
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
        windowNotificationSlots.release(slot, owner);
        gateway.messages.add(_message);
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsOneWidget);
        focus.report(viewing(null));
        await tester.pumpAndSettle();
        expect(controller.chats.last, isNull);
        expect(find.byType(SnackBar), findsNothing);
      },
    );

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

    testWidgets('muting a queued host keeps the other request visible', (
      tester,
    ) async {
      final edits = StreamController<HostNotificationPrefs>();
      addTearDown(edits.close);
      final (gateway, controller, _) = await _pump(
        tester,
        target: target,
        watchPrefs: (id) => id == 5 ? edits.stream : const Stream.empty(),
      );
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      controller.target = const PushNavigationTarget(
        hostId: 5,
        kind: PushEventKind.input,
      );
      gateway.messages.add(_message);
      await tester.pumpAndSettle();
      edits.add(
        const HostNotificationPrefs().withMuteUntil(
          DateTime.now().add(const Duration(hours: 1)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(pushForegroundMessage(target.kind)), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold)))
          .hideCurrentSnackBar();
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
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
      final programNotice = TerminalNotificationPayload(
        hostId: 4,
        connectionId: 22,
        notificationIdentifier: 'build',
        tmuxSessionName: 'main',
        tmuxWindowIndex: 2,
        tmuxWindowId: '@3',
        processGeneration: currentNotificationProcessGeneration,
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
      );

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
      );
      const PushPageFocus shell = (
        hostId: 4,
        connectionId: 21,
        sessionName: null,
        windowId: null,
        bridgeId: null,
        acpSessionId: null,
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
