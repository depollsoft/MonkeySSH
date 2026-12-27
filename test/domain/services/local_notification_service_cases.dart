import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/push/push_tap_payload.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';

import '../../helpers/permission_channel_test_helper.dart';
import 'acp_notification_location_cases.dart';
import 'acp_notification_target_cases.dart';

class _DesktopNotifications extends Fake
    implements FlutterLocalNotificationsPlugin {
  bool ready = false;
  bool launchQueried = false;
  bool canInitialize = true;
  NotificationDetails? shown;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => ready = canInitialize;

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async {
    launchQueried = true;
    if (!ready) throw StateError('Plugin is not initialized');
    return null;
  }

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() => null;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    shown = notificationDetails;
  }
}

/// Registers tests from local_notification_service_test.dart.
void registerDomainServicesLocalNotificationServiceTests() {
  group('local_notification_service', () {
    group('local_notification_service', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      // Unit tests do not run the native plugin registrant.
      AndroidFlutterLocalNotificationsPlugin.registerWith();

      test('Windows initializes before querying launch details', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final plugin = _DesktopNotifications();
        final service = LocalNotificationService(plugin: plugin);
        addTearDown(service.dispose);
        expect(await service.initialize(), isTrue);
        expect(plugin.ready, isTrue);
        expect(plugin.launchQueried, isTrue);
        final unavailable = _DesktopNotifications()..canInitialize = false;
        final failed = LocalNotificationService(plugin: unavailable);
        addTearDown(failed.dispose);
        expect(await failed.initialize(), isFalse);
        expect(unavailable.launchQueried, isFalse);
      });

      test(
        'Linux suppresses sound for ordinary agent and tmux alerts',
        () async {
          debugDefaultTargetPlatformOverride = TargetPlatform.linux;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          final plugin = _DesktopNotifications();
          final service = LocalNotificationService(plugin: plugin);
          addTearDown(service.dispose);
          await service.showTmuxAlert(
            notificationId: 42,
            title: 'Ready',
            body: 'Done',
            payload: const TmuxAlertNotificationPayload(
              hostId: 7,
              connectionId: 21,
              tmuxSessionName: 'main',
              windowIndex: 1,
            ),
          );
          expect(plugin.shown?.linux?.suppressSound, isTrue);
          expect(plugin.shown?.windows?.audio?.isSilent, isTrue);
        },
      );

      test(
        'terminal dispatch preserves permission and missing-plugin results',
        () async {
          const channel = MethodChannel(
            'dexterous.com/flutter/local_notifications',
          );
          const payload = TerminalNotificationPayload(
            hostId: 7,
            connectionId: 21,
          );
          final previousPlatform = FlutterLocalNotificationsPlatform.instance;
          FlutterLocalNotificationsPlatform.instance =
              IOSFlutterLocalNotificationsPlugin();
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          final service = LocalNotificationService();
          final calls = <MethodCall>[];
          var permission = AppPermissionStatus.granted;
          var missingPlugin = false;
          final permissionCalls = answerPermissionChannel(
            (_) async => permission.name,
          );
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                ..setMockMethodCallHandler(channel, (call) async {
                  calls.add(call);
                  if (call.method == 'getNotificationAppLaunchDetails') {
                    return null;
                  }
                  if (call.method == 'show') {
                    if (missingPlugin) throw MissingPluginException();
                    expect(
                      call.arguments,
                      containsPair(
                        'payload',
                        payload
                            .withProcessGeneration(
                              currentNotificationProcessGeneration,
                            )
                            .encode(),
                      ),
                    );
                    expect(call.arguments, containsPair('id', 42));
                  }
                  return true;
                });
          addTearDown(() {
            service.dispose();
            messenger.setMockMethodCallHandler(channel, null);
            FlutterLocalNotificationsPlatform.instance = previousPlatform;
            debugDefaultTargetPlatformOverride = null;
          });
          for (final sound in TerminalNotificationSound.values) {
            for (final scenario in [
              (AppPermissionStatus.granted, false),
              (AppPermissionStatus.denied, false),
              (AppPermissionStatus.permanentlyDenied, false),
              (AppPermissionStatus.granted, true),
            ]) {
              (permission, missingPlugin) = scenario;
              calls.clear();
              permissionCalls.clear();
              expect(
                await service.showTerminalNotification(
                  notificationId: 42,
                  title: 'Ready',
                  body: 'Done',
                  payload: payload,
                  sound: sound,
                ),
                permission.isGranted && !missingPlugin,
              );
              // Permission comes from the app's channel, not the plugin.
              expect(
                permissionCalls.map((call) => (call.method, call.arguments)),
                [('request', AppPermission.notifications.name)],
              );
              expect(
                calls.where((call) => call.method == 'requestPermissions'),
                isEmpty,
              );
              expect(
                calls.where((call) => call.method == 'show'),
                hasLength(permission.isGranted ? 1 : 0),
              );
            }
          }
          calls.clear();
          await service.clearTerminalNotification(42);
          await service.clearTerminalNotification(43);
          expect(calls.map((call) => (call.method, call.arguments)), [
            ('cancel', 42),
            ('cancel', 43),
          ]);
        },
      );

      test('android asks the permissions channel, not the plugin', () async {
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final previousPlatform = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance =
            AndroidFlutterLocalNotificationsPlugin();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final service = LocalNotificationService();
        final pluginCalls = <String>[];
        var permission = AppPermissionStatus.granted;
        final permissionCalls = answerPermissionChannel(
          (_) async => permission.name,
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(channel, (call) async {
                pluginCalls.add(call.method);
                if (call.method == 'getNotificationAppLaunchDetails') {
                  return null;
                }
                return true;
              });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          FlutterLocalNotificationsPlatform.instance = previousPlatform;
          debugDefaultTargetPlatformOverride = null;
        });

        for (final status in AppPermissionStatus.values) {
          permission = status;
          pluginCalls.clear();
          permissionCalls.clear();
          expect(
            await service.showTerminalNotification(
              notificationId: 42,
              title: 'Ready',
              body: 'Done',
              payload: const TerminalNotificationPayload(
                hostId: 7,
                connectionId: 21,
              ),
            ),
            status.isGranted,
            reason: status.name,
          );
          expect(permissionCalls, hasLength(1));
          expect(
            pluginCalls,
            isNot(contains('requestNotificationsPermission')),
          );
          expect(pluginCalls.contains('show'), status.isGranted);
        }
      });

      // A push for a window lands in the slot the app's own notifications for
      // it use; the app clears what it showed there, never the push.
      test('android leaves a push in a window slot', () async {
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final previousPlatform = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance =
            AndroidFlutterLocalNotificationsPlugin();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final service = LocalNotificationService();
        final cancelled = <Object?>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(channel, (call) async {
                switch (call.method) {
                  case 'getNotificationAppLaunchDetails':
                    return null;
                  case 'getActiveNotifications':
                    return [
                      {'id': 7, 'channelId': 'agent-attention'},
                      {'id': 8, 'channelId': 'agent-updates-v2'},
                      {'id': 9, 'channelId': 'tmux-alerts'},
                      // Android before 8: no channel, but a push's tap payload.
                      {'id': 11, 'payload': pushTapPayload('sealed')},
                    ];
                  case 'cancel':
                    cancelled.add((call.arguments as Map)['id']);
                }
                return true;
              });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          FlutterLocalNotificationsPlatform.instance = previousPlatform;
          debugDefaultTargetPlatformOverride = null;
        });

        for (final id in [7, 8, 9, 10, 11]) {
          await service.clearWindowNotification(id);
        }
        expect(cancelled, [9, 10]);
      });

      for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
        test('${platform.name} lists and removes what was delivered', () async {
          const channel = MethodChannel(
            'dexterous.com/flutter/local_notifications',
          );
          const pushes = MethodChannel(
            'xyz.depollsoft.monkeyssh/delivered_push_notifications',
          );
          final previousPlatform = FlutterLocalNotificationsPlatform.instance;
          FlutterLocalNotificationsPlatform.instance =
              platform == TargetPlatform.android
              ? AndroidFlutterLocalNotificationsPlugin()
              : IOSFlutterLocalNotificationsPlugin();
          debugDefaultTargetPlatformOverride = platform;
          final service = LocalNotificationService();
          final cancelled = <Object?>[];
          final removed = <Object?>[];
          const bell = '{"type":"tmux-alert"}';
          var showing = bell;
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                ..setMockMethodCallHandler(channel, (call) async {
                  switch (call.method) {
                    case 'getNotificationAppLaunchDetails':
                      return null;
                    case 'getActiveNotifications':
                      return [
                        {'id': 7, 'payload': pushTapPayload('sealed')},
                        {'id': 9, 'payload': showing},
                        // Nothing says what these were about.
                        {'id': 10},
                        {'id': 0, 'payload': ''},
                      ];
                    case 'cancel':
                      cancelled.add(
                        call.arguments is Map
                            ? (call.arguments as Map)['id']
                            : call.arguments,
                      );
                  }
                  return true;
                })
                ..setMockMethodCallHandler(pushes, (call) async {
                  if (call.method == 'list') {
                    return [
                      {'id': 'collapse', 'p': 'sealed-remote'},
                      {'id': '', 'p': 'sealed'},
                      {'id': 'no-payload'},
                    ];
                  }
                  final asked = (call.arguments as Map)['pushes'] as List;
                  removed.add(asked);
                  return [for (final push in asked) (push as Map)['id']];
                });
          addTearDown(() {
            service.dispose();
            messenger
              ..setMockMethodCallHandler(channel, null)
              ..setMockMethodCallHandler(pushes, null);
            FlutterLocalNotificationsPlatform.instance = previousPlatform;
            debugDefaultTargetPlatformOverride = null;
          });

          final delivered = await service.deliveredNotifications();
          expect(
            [for (final one in delivered) (one.payload, one.pushPayload)],
            [
              (null, 'sealed'),
              (bell, null),
              if (platform == TargetPlatform.iOS) (null, 'sealed-remote'),
            ],
          );
          expect(
            await service.removeDeliveredNotifications(delivered),
            unorderedEquals(delivered),
          );
          // Unlike clearWindowNotification, this removes a push too.
          expect(cancelled, [7, 9]);
          // The payload goes along so a replacement is left alone.
          expect(removed, [
            if (platform == TargetPlatform.iOS)
              [
                {'id': 'collapse', 'p': 'sealed-remote'},
              ],
          ]);

          // A newer notification that took the id meanwhile stays.
          showing = '{"type":"terminal-notification"}';
          cancelled.clear();
          expect(
            (await service.removeDeliveredNotifications(delivered))
                .map((one) => one.payload),
            isNot(contains(bell)),
          );
          expect(cancelled, [7]);
        });
      }

      test(
        'a native chat notification says which host events it is about',
        () async {
          const channel = MethodChannel(
            'dexterous.com/flutter/local_notifications',
          );
          final previousPlatform = FlutterLocalNotificationsPlatform.instance;
          FlutterLocalNotificationsPlatform.instance =
              IOSFlutterLocalNotificationsPlugin();
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          answerPermissionChannel(
            (_) async => AppPermissionStatus.granted.name,
          );
          final service = LocalNotificationService();
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                ..setMockMethodCallHandler(
                  channel,
                  (call) async =>
                      call.method == 'getNotificationAppLaunchDetails'
                      ? null
                      : true,
                );
          final raised = <AcpNotificationKind, List<String>>{};
          late AcpNotificationKind showing;
          final subscription = LocalNotificationService.raised.stream.listen(
            (notification) => raised[showing] = notification.events,
          );
          addTearDown(() async {
            await subscription.cancel();
            service.dispose();
            messenger.setMockMethodCallHandler(channel, null);
            FlutterLocalNotificationsPlatform.instance = previousPlatform;
            debugDefaultTargetPlatformOverride = null;
          });

          for (final kind in AcpNotificationKind.values) {
            showing = kind;
            await service.showAcpNotification(
              notificationId: kind.index,
              title: 'Agent',
              body: 'Open the app.',
              payload: AcpNotificationPayload(
                kind: kind,
                hostId: 7,
                providerId: 'claude',
                bridgeId: 'bridge',
                acpSessionId: 'session',
              ),
              requestIds: ['3', '"x"'],
            );
          }
          expect(raised, {
            AcpNotificationKind.completion: ['finished:bridge'],
            AcpNotificationKind.permission: [
              'permission:bridge:3',
              'permission:bridge:"x"',
            ],
            AcpNotificationKind.input: ['input:bridge:3', 'input:bridge:"x"'],
            // The host has no such event.
            AcpNotificationKind.writeApproval: <String>[],
          });
        },
      );

      test('a push clears only what the app raised in a slot', () {
        final active = [
          const ActiveNotification(id: 1, channelId: 'agent-updates-v2'),
          const ActiveNotification(id: 2, channelId: 'tmux-alerts'),
          ActiveNotification(id: 3, payload: pushTapPayload('sealed')),
        ];
        expect(localNotificationSlots(active, [1, 2, 3, 4]), [2]);
      });

      test('macOS still asks the plugin and passes the sound choice', () async {
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final previousPlatform = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance =
            MacOSFlutterLocalNotificationsPlugin();
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        final service = LocalNotificationService();
        final requests = <Object?>[];
        var permitted = true;
        final permissionCalls = answerPermissionChannel((_) async => 'granted');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(channel, (call) async {
                if (call.method == 'getNotificationAppLaunchDetails') {
                  return null;
                }
                if (call.method == 'requestPermissions') {
                  requests.add((call.arguments as Map)['sound']);
                  return permitted;
                }
                return true;
              });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          FlutterLocalNotificationsPlatform.instance = previousPlatform;
          debugDefaultTargetPlatformOverride = null;
        });

        for (final sound in TerminalNotificationSound.values) {
          for (final allowed in [true, false]) {
            permitted = allowed;
            expect(
              await service.showTerminalNotification(
                notificationId: 42,
                title: 'Ready',
                body: 'Done',
                payload: const TerminalNotificationPayload(
                  hostId: 7,
                  connectionId: 21,
                ),
                sound: sound,
              ),
              allowed,
            );
            expect(
              requests.removeLast(),
              sound == TerminalNotificationSound.system,
            );
          }
        }
        expect(permissionCalls, isEmpty);
      });

      test('a rejected permission request skips the notification', () async {
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final previousPlatform = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance =
            IOSFlutterLocalNotificationsPlugin();
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final service = LocalNotificationService();
        var shown = 0;
        answerPermissionChannel(
          (_) async => throw PlatformException(code: 'invalid_args'),
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(channel, (call) async {
                if (call.method == 'show') shown++;
                return null;
              });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          FlutterLocalNotificationsPlatform.instance = previousPlatform;
          debugDefaultTargetPlatformOverride = null;
        });

        expect(
          await service.showTerminalNotification(
            notificationId: 42,
            title: 'Ready',
            body: 'Done',
            payload: const TerminalNotificationPayload(
              hostId: 7,
              connectionId: 21,
            ),
          ),
          isFalse,
        );
        expect(shown, 0);
      });

      for (final delayPermission in [true, false]) {
        final delayedStep = delayPermission ? 'permission request' : 'show';
        test(
          'tmux cancellation waits for delayed $delayedStep and retires its queue',
          () async {
            const channel = MethodChannel(
              'dexterous.com/flutter/local_notifications',
            );
            final previousPlatform = FlutterLocalNotificationsPlatform.instance;
            FlutterLocalNotificationsPlatform.instance =
                IOSFlutterLocalNotificationsPlugin();
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            final service = LocalNotificationService();
            final pending = Completer<void>();
            final started = Completer<void>();
            final delivered = <int>{};
            final operations = <String>[];
            answerPermissionChannel((_) async {
              if (delayPermission && !started.isCompleted) {
                started.complete();
                await pending.future;
              }
              return 'granted';
            });
            final messenger =
                TestDefaultBinaryMessengerBinding
                    .instance
                    .defaultBinaryMessenger
                  ..setMockMethodCallHandler(channel, (call) async {
                    if (call.method == 'getNotificationAppLaunchDetails') {
                      return null;
                    }
                    if (!delayPermission &&
                        call.method == 'show' &&
                        !started.isCompleted) {
                      started.complete();
                      await pending.future;
                    }
                    if (call.method == 'show') {
                      final id = (call.arguments as Map)['id'] as int;
                      delivered.add(id);
                      operations.add('show $id');
                    } else if (call.method == 'cancel') {
                      final id = call.arguments as int;
                      delivered.remove(id);
                      operations.add('cancel $id');
                    }
                    return true;
                  });
            addTearDown(() {
              service.dispose();
              messenger.setMockMethodCallHandler(channel, null);
              FlutterLocalNotificationsPlatform.instance = previousPlatform;
              debugDefaultTargetPlatformOverride = null;
            });
            Future<void> show(int id) => service.showTmuxAlert(
              notificationId: id,
              title: 'Ready',
              body: 'Done',
              payload: const TmuxAlertNotificationPayload(
                hostId: 7,
                connectionId: 21,
                tmuxSessionName: 'main',
                windowIndex: 1,
              ),
            );

            final showing = show(42);
            await started.future;
            final clearing = service.clearTerminalNotification(42);
            // A pending permission dialog or platform show must not block other IDs.
            await show(43);
            expect(delivered, {43});
            expect(operations, ['show 43']);
            pending.complete();
            await Future.wait([showing, clearing]);
            expect(operations, ['show 43', 'show 42', 'cancel 42']);
            expect(delivered, {43});
            expect(service.pendingNotificationOperationCount, 0);

            // The same ID can be used again after its previous queue was removed.
            await show(42);
            expect(delivered, {42, 43});
            await service.clearTerminalNotification(42);
            expect(delivered, {43});
            expect(service.pendingNotificationOperationCount, 0);
          },
        );
      }

      test('a failed tmux show does not prevent queued cancellation', () async {
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final previousPlatform = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance =
            IOSFlutterLocalNotificationsPlugin();
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final service = LocalNotificationService();
        final cancelled = <int>[];
        answerPermissionChannel((_) async => 'granted');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(channel, (call) async {
                if (call.method == 'getNotificationAppLaunchDetails') {
                  return null;
                }
                if (call.method == 'show') {
                  throw PlatformException(code: 'failed');
                }
                if (call.method == 'cancel') {
                  cancelled.add(call.arguments as int);
                }
                return true;
              });
        addTearDown(() {
          service.dispose();
          messenger.setMockMethodCallHandler(channel, null);
          FlutterLocalNotificationsPlatform.instance = previousPlatform;
          debugDefaultTargetPlatformOverride = null;
        });
        final showing = service.showTmuxAlert(
          notificationId: 42,
          title: 'Ready',
          body: 'Done',
          payload: const TmuxAlertNotificationPayload(
            hostId: 7,
            connectionId: 21,
            tmuxSessionName: 'main',
            windowIndex: 1,
          ),
        );
        final expectedError = expectLater(
          showing,
          throwsA(isA<PlatformException>()),
        );
        final clearing = service.clearTerminalNotification(42);
        await expectedError;
        await clearing;
        expect(cancelled, [42]);
        expect(service.pendingNotificationOperationCount, 0);
      });

      group('TmuxAlertNotificationPayload', () {
        test('round-trips tmux alert routing fields', () {
          const payload = TmuxAlertNotificationPayload(
            hostId: 12,
            connectionId: 34,
            tmuxSessionName: 'work',
            windowIndex: 5,
            windowId: '@9',
            processGeneration: 'gen-1',
          );

          expect(
            TmuxAlertNotificationPayload.decode(payload.encode()),
            payload,
          );
        });

        test('decodes legacy payloads without processGeneration as stale', () {
          for (final raw in [
            jsonEncode({
              'type': 'tmux-alert',
              'version': 1,
              'hostId': 12,
              'connectionId': 1,
              'tmuxSessionName': 'work',
              'windowIndex': 5,
              'windowId': '@9',
            }),
            jsonEncode({
              'type': 'tmux-alert',
              'version': 1,
              'hostId': 12,
              'connectionId': 1,
              'tmuxSessionName': 'work',
              'windowIndex': 5,
              'windowId': '@9',
              'processGeneration': '   ',
            }),
            jsonEncode({
              'type': 'tmux-alert',
              'version': 1,
              'hostId': 12,
              'connectionId': 1,
              'tmuxSessionName': 'work',
              'windowIndex': 5,
              'windowId': '@9',
              'processGeneration': 42,
            }),
          ]) {
            final decoded = TmuxAlertNotificationPayload.decode(raw);
            expect(decoded, isNotNull);
            expect(
              decoded!.processGeneration,
              legacyMissingNotificationProcessGeneration,
            );
            expect(
              isCurrentNotificationProcessGeneration(decoded.processGeneration),
              isFalse,
            );
            expect(
              buildTmuxAlertTerminalLocation(decoded),
              '/terminal/12?tmuxSession=work&tmuxWindow=5&tmuxWindowId=%409',
            );
          }
        });

        test('ignores malformed and unrelated payloads', () {
          expect(TmuxAlertNotificationPayload.decode(null), isNull);
          expect(TmuxAlertNotificationPayload.decode('not json'), isNull);
          expect(
            TmuxAlertNotificationPayload.decode('{"type":"other"}'),
            isNull,
          );
          expect(
            TmuxAlertNotificationPayload.decode(
              '{"type":"tmux-alert","version":1,"hostId":12}',
            ),
            isNull,
          );
          expect(
            TmuxAlertNotificationPayload.decode(
              '{"type":"tmux-alert","version":1,"hostId":12,'
              '"connectionId":34,"tmuxSessionName":"work","windowIndex":5,'
              '"windowId":"not-a-window-id"}',
            ),
            isNull,
          );
        });
      });

      test(
        'buildTmuxAlertTerminalLocation targets the source connection window',
        () {
          final location = buildTmuxAlertTerminalLocation(
            const TmuxAlertNotificationPayload(
              hostId: 12,
              connectionId: 34,
              tmuxSessionName: 'project main',
              windowIndex: 5,
              windowId: '@9',
            ),
          );

          expect(
            location,
            '/terminal/12?connectionId=34&tmuxSession=project+main&tmuxWindow=5&tmuxWindowId=%409',
          );
        },
      );

      test('buildTmuxAlertTerminalLocation omits connectionId on stale process generation', () {
        final staleLocation = buildTmuxAlertTerminalLocation(
          const TmuxAlertNotificationPayload(
            hostId: 12,
            connectionId: 1,
            tmuxSessionName: 'work',
            windowIndex: 5,
            windowId: '@9',
            processGeneration: 'previous-process-gen',
          ),
        );

        expect(
          staleLocation,
          '/terminal/12?tmuxSession=work&tmuxWindow=5&tmuxWindowId=%409',
        );

        final currentLocation = buildTmuxAlertTerminalLocation(
          TmuxAlertNotificationPayload(
            hostId: 12,
            connectionId: 1,
            tmuxSessionName: 'work',
            windowIndex: 5,
            windowId: '@9',
            processGeneration: currentNotificationProcessGeneration,
          ),
        );
        final parsed = Uri.parse(currentLocation);
        expect(parsed.path, '/terminal/12');
        expect(parsed.queryParameters['connectionId'], '1');
        expect(
          parsed.queryParameters[notificationProcessGenerationQueryKey],
          currentNotificationProcessGeneration,
        );
      });

      group('TerminalNotificationPayload', () {
        test('round-trips terminal notification routing fields', () {
          const payload = TerminalNotificationPayload(
            hostId: 7,
            connectionId: 21,
            platformNotificationId: 4321,
            notificationIdentifier: 'build',
            reportsActivation: true,
            focusOnActivation: false,
            processGeneration: 'gen-1',
          );

          expect(TerminalNotificationPayload.decode(payload.encode()), payload);
        });

        test('round-trips mux window routing fields', () {
          const payload = TerminalNotificationPayload(
            hostId: 7,
            connectionId: 21,
            tmuxSessionName: 'work',
            tmuxWindowIndex: 3,
            tmuxWindowId: '@9',
            processGeneration: 'gen-1',
          );

          expect(TerminalNotificationPayload.decode(payload.encode()), payload);
        });

        test('decodes legacy navigation-only payloads as stale', () {
          final decoded = TerminalNotificationPayload.decode(
            '{"type":"terminal-notification","version":1,'
            '"hostId":7,"connectionId":1}',
          );
          expect(
            decoded,
            const TerminalNotificationPayload(
              hostId: 7,
              connectionId: 1,
              processGeneration: legacyMissingNotificationProcessGeneration,
            ),
          );
          expect(
            isCurrentNotificationProcessGeneration(decoded!.processGeneration),
            isFalse,
          );
          expect(buildTerminalNotificationLocation(decoded), '/terminal/7');
        });

        test('decodes version 3 payloads without window context as stale', () {
          final decoded = TerminalNotificationPayload.decode(
            '{"type":"terminal-notification","version":3,'
            '"hostId":7,"connectionId":21,'
            '"platformNotificationId":4321,'
            '"reportsActivation":false,"focusOnActivation":true}',
          );
          expect(
            decoded,
            const TerminalNotificationPayload(
              hostId: 7,
              connectionId: 21,
              platformNotificationId: 4321,
              processGeneration: legacyMissingNotificationProcessGeneration,
            ),
          );
          expect(
            isCurrentNotificationProcessGeneration(decoded!.processGeneration),
            isFalse,
          );
        });

        test('decodes blank or non-string processGeneration as stale while keeping in-process null current', () {
          for (final raw in [
            jsonEncode({
              'type': 'terminal-notification',
              'version': 4,
              'hostId': 7,
              'connectionId': 1,
              'reportsActivation': true,
              'processGeneration': '  ',
            }),
            jsonEncode({
              'type': 'terminal-notification',
              'version': 4,
              'hostId': 7,
              'connectionId': 1,
              'reportsActivation': true,
              'processGeneration': 123,
            }),
          ]) {
            final decoded = TerminalNotificationPayload.decode(raw);
            expect(decoded, isNotNull);
            expect(
              decoded!.processGeneration,
              legacyMissingNotificationProcessGeneration,
            );
            expect(
              isCurrentNotificationProcessGeneration(decoded.processGeneration),
              isFalse,
            );
            expect(buildTerminalNotificationLocation(decoded), '/terminal/7');
          }

          // Trusted in-process payloads without a persisted generation stay
          // current and keep connectionId.
          const inProcess = TerminalNotificationPayload(
            hostId: 7,
            connectionId: 1,
            reportsActivation: true,
          );
          expect(inProcess.processGeneration, isNull);
          expect(
            isCurrentNotificationProcessGeneration(inProcess.processGeneration),
            isTrue,
          );
          expect(
            buildTerminalNotificationLocation(inProcess),
            '/terminal/7?connectionId=1',
          );
        });

        test('rejects unknown payload versions', () {
          expect(
            TerminalNotificationPayload.decode(
              '{"type":"terminal-notification","version":99,'
              '"hostId":7,"connectionId":21}',
            ),
            isNull,
          );
        });

        test('sanitizes malformed mux window fields to session routing', () {
          expect(
            TerminalNotificationPayload.decode(
              jsonEncode({
                'type': 'terminal-notification',
                'version': 4,
                'hostId': 7,
                'connectionId': 21,
                'tmuxSessionName': '  ',
                'tmuxWindowIndex': -1,
                'tmuxWindowId': 'not-a-window-id',
              }),
            ),
            const TerminalNotificationPayload(
              hostId: 7,
              connectionId: 21,
              processGeneration: legacyMissingNotificationProcessGeneration,
            ),
          );
        });

        test(
          'ignores wrong-typed mux window fields instead of dropping taps',
          () {
            expect(
              TerminalNotificationPayload.decode(
                jsonEncode({
                  'type': 'terminal-notification',
                  'version': 4,
                  'hostId': 7,
                  'connectionId': 21,
                  'tmuxSessionName': 42,
                  'tmuxWindowIndex': '3',
                  'tmuxWindowId': true,
                }),
              ),
              const TerminalNotificationPayload(
                hostId: 7,
                connectionId: 21,
                processGeneration: legacyMissingNotificationProcessGeneration,
              ),
            );
          },
        );

        test('ignores malformed and unrelated payloads', () {
          expect(TerminalNotificationPayload.decode(null), isNull);
          expect(TerminalNotificationPayload.decode('not json'), isNull);
          expect(
            TerminalNotificationPayload.decode('{"type":"tmux-alert"}'),
            isNull,
          );
          expect(
            TerminalNotificationPayload.decode(
              '{"type":"terminal-notification","version":1,"hostId":7}',
            ),
            isNull,
          );
        });
      });

      group('buildNotificationSubtitle', () {
        test('joins context, dropping blanks and repeats of the title', () {
          expect(
            buildNotificationSubtitle(<String?>[
              ' devbox ',
              'work',
              null,
              '',
              'Fix  login',
              'Claude Code',
            ], title: 'fix login'),
            'devbox · work · Claude Code',
          );
        });

        test('drops parts that repeat an earlier part', () {
          expect(
            buildNotificationSubtitle(const <String?>[
              'devbox',
              'Devbox',
              'work',
            ]),
            'devbox · work',
          );
        });

        test('returns null when nothing is left', () {
          expect(
            buildNotificationSubtitle(const <String?>[
              null,
              ' ',
              'Title',
            ], title: 'title'),
            isNull,
          );
          expect(buildNotificationSubtitle(const <String?>[]), isNull);
        });
      });

      test('subtitle reaches the Darwin subtitle and Android sub-text', () {
        final terminal = buildTerminalNotificationDetails(
          urgency: TerminalNotificationUrgency.normal,
          sound: TerminalNotificationSound.silent,
          subtitle: 'devbox · work',
        );
        expect(terminal.android?.subText, 'devbox · work');
        expect(terminal.iOS?.subtitle, 'devbox · work');
        expect(terminal.macOS?.subtitle, 'devbox · work');

        final bare = buildTerminalNotificationDetails(
          urgency: TerminalNotificationUrgency.normal,
          sound: TerminalNotificationSound.silent,
        );
        expect(bare.android?.subText, isNull);
        expect(bare.iOS?.subtitle, isNull);
      });

      test('Kitty urgency and sound map to native notification details', () {
        final quiet = buildTerminalNotificationDetails(
          urgency: TerminalNotificationUrgency.low,
          sound: TerminalNotificationSound.silent,
          timeout: const Duration(milliseconds: 1250),
        );
        expect(
          quiet.android?.channelId,
          terminalNotificationLowSilentChannelId,
        );
        expect(quiet.android?.importance, Importance.low);
        expect(quiet.android?.priority, Priority.low);
        expect(quiet.android?.playSound, isFalse);
        expect(quiet.linux?.suppressSound, isTrue);
        expect(quiet.windows?.audio?.isSilent, isTrue);
        expect(quiet.android?.silent, isTrue);
        expect(quiet.android?.timeoutAfter, 1250);
        expect(quiet.iOS?.presentSound, isFalse);
        expect(quiet.iOS?.interruptionLevel, InterruptionLevel.passive);

        final critical = buildTerminalNotificationDetails(
          urgency: TerminalNotificationUrgency.critical,
          sound: TerminalNotificationSound.system,
        );
        expect(
          critical.android?.channelId,
          terminalNotificationCriticalChannelId,
        );
        expect(critical.android?.importance, Importance.max);
        expect(critical.android?.priority, Priority.max);
        expect(critical.android?.playSound, isTrue);
        expect(critical.linux?.suppressSound, isFalse);
        expect(critical.windows?.audio, isNull);
        expect(critical.iOS?.presentSound, isTrue);
        expect(critical.iOS?.interruptionLevel, InterruptionLevel.active);

        final channels =
            LocalNotificationService.debugTerminalNotificationChannels;
        for (final channelId in <String>{
          terminalNotificationLowSilentChannelId,
          terminalNotificationSilentChannelId,
          terminalNotificationCriticalSilentChannelId,
        }) {
          expect(
            channels
                .singleWhere((channel) => channel.id == channelId)
                .playSound,
            isFalse,
          );
        }
      });

      test(
        'Kitty identifiers replace within a connection without collisions',
        () {
          expect(
            buildTerminalNotificationId(21, identifier: 'build'),
            buildTerminalNotificationId(21, identifier: 'build'),
          );
          expect(
            buildTerminalNotificationId(21, identifier: 'build'),
            isNot(buildTerminalNotificationId(21, identifier: 'deploy')),
          );
          expect(
            buildTerminalNotificationId(21, identifier: 'build'),
            isNot(buildTerminalNotificationId(22, identifier: 'build')),
          );
          expect(
            buildTerminalNotificationId(21, identifier: 'build/a'),
            isNot(buildTerminalNotificationId(21, identifier: 'build+a')),
          );
        },
      );

      test('buildTerminalNotificationLocation targets the emitting window', () {
        final location = buildTerminalNotificationLocation(
          const TerminalNotificationPayload(
            hostId: 7,
            connectionId: 21,
            tmuxSessionName: 'work',
            tmuxWindowIndex: 3,
            tmuxWindowId: '@9',
          ),
        );

        expect(
          location,
          '/terminal/7?connectionId=21&tmuxSession=work&tmuxWindow=3&tmuxWindowId=%409',
        );
      });

      test(
        'buildTerminalNotificationLocation omits partial window context',
        () {
          final location = buildTerminalNotificationLocation(
            const TerminalNotificationPayload(
              hostId: 7,
              connectionId: 21,
              tmuxWindowIndex: 3,
              tmuxWindowId: '@9',
            ),
          );

          expect(location, '/terminal/7?connectionId=21');
        },
      );

      test('buildTerminalNotificationLocation omits connectionId on stale process generation', () {
        final staleLocation = buildTerminalNotificationLocation(
          const TerminalNotificationPayload(
            hostId: 7,
            connectionId: 1,
            tmuxSessionName: 'work',
            tmuxWindowIndex: 3,
            tmuxWindowId: '@9',
            processGeneration: 'stale-gen',
          ),
        );

        expect(
          staleLocation,
          '/terminal/7?tmuxSession=work&tmuxWindow=3&tmuxWindowId=%409',
        );
      });

      group('AcpNotificationPayload', () {
        test('round-trips completion, permission, and write fields', () {
          const completion = AcpNotificationPayload(
            kind: AcpNotificationKind.completion,
            hostId: 3,
            providerId: 'builtin:copilot-cli',
            bridgeId: 'bridge-1',
            acpSessionId: 'session-1',
          );
          const permission = AcpNotificationPayload(
            kind: AcpNotificationKind.permission,
            hostId: 3,
            providerId: 'builtin:opencode',
            bridgeId: 'bridge-2',
            acpSessionId: 'session-2',
          );

          const write = AcpNotificationPayload(
            kind: AcpNotificationKind.writeApproval,
            hostId: 3,
            providerId: 'builtin:opencode',
            bridgeId: 'bridge-2',
            acpSessionId: 'session-2',
          );

          expect(
            AcpNotificationPayload.decode(completion.encode()),
            completion,
          );
          expect(
            AcpNotificationPayload.decode(permission.encode()),
            permission,
          );
          expect(AcpNotificationPayload.decode(write.encode()), write);
          expect(
            acpNotificationIdFor(permission),
            acpNotificationIdFor(permission),
          );
          expect(
            acpNotificationIdFor(write),
            isNot(acpNotificationIdFor(permission)),
          );
          expect(
            acpNotificationIdFor(write),
            inInclusiveRange(0x40000000, 0x7fffffff),
          );
          expect(
            buildTerminalNotificationId(3, identifier: 'session-2'),
            inInclusiveRange(0, 0x3fffffff),
          );
        });

        test('ignores malformed and unrelated payloads', () {
          expect(AcpNotificationPayload.decode(null), isNull);
          expect(AcpNotificationPayload.decode('not json'), isNull);
          expect(
            AcpNotificationPayload.decode('{"type":"tmux-alert"}'),
            isNull,
          );
          expect(
            AcpNotificationPayload.decode(
              '{"type":"acp-notification","version":1,"kind":"completion"}',
            ),
            isNull,
          );
          expect(
            AcpNotificationPayload.decode(
              '{"type":"acp-notification","version":1,"kind":"unknown-kind",'
              '"hostId":3,"providerId":"builtin:copilot-cli",'
              '"bridgeId":"bridge-1","acpSessionId":"session-1"}',
            ),
            isNull,
          );
        });

        test('does not decode as a tmux alert or terminal notification', () {
          const payload = AcpNotificationPayload(
            kind: AcpNotificationKind.completion,
            hostId: 3,
            providerId: 'builtin:copilot-cli',
            bridgeId: 'bridge-1',
            acpSessionId: 'session-1',
          );
          expect(TmuxAlertNotificationPayload.decode(payload.encode()), isNull);
          expect(TerminalNotificationPayload.decode(payload.encode()), isNull);
        });

        test('encode never includes prompt/tool/path/content fields', () {
          const payload = AcpNotificationPayload(
            kind: AcpNotificationKind.permission,
            hostId: 3,
            providerId: 'builtin:copilot-cli',
            bridgeId: 'bridge-1',
            acpSessionId: 'session-1',
          );
          final encoded = payload.encode();
          for (final forbidden in [
            'prompt',
            'tool',
            'path',
            'content',
            'title',
          ]) {
            expect(encoded.toLowerCase(), isNot(contains(forbidden)));
          }
        });
      });

      test(
        'buildAcpNotificationLocation deep-links to the native terminal',
        () {
          final location = buildAcpNotificationLocation(
            const AcpNotificationPayload(
              kind: AcpNotificationKind.completion,
              hostId: 3,
              providerId: 'builtin:copilot-cli',
              bridgeId: 'bridge-1',
              acpSessionId: 'session-1',
            ),
          );

          final uri = Uri.parse(location);
          expect(uri.path, '/terminal/3');
          expect(uri.queryParameters[acpAgentChatSessionQueryKey], 'session-1');
          // Must not target the nonexistent /home route.
          expect(location.startsWith('/home'), isFalse);
        },
      );
    });
    registerAcpNotificationLocationTests();
    registerAcpNotificationTargetTests();
  });
}
