import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart' as time;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/acp_lifecycle_service.dart';
import 'package:monkeyssh/domain/services/acp_notification_buttons.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';
import '../../helpers/permission_channel_test_helper.dart';

const _plugin = MethodChannel('dexterous.com/flutter/local_notifications');
const _actions = MethodChannel(
  'xyz.depollsoft.monkeyssh/acp_notification_actions',
);
const _allow = {
  'kind': 'allow_once',
  'optionId': 'single',
  'name': 'Private label',
};
const _deny = {'kind': 'reject_once', 'optionId': 'refuse', 'name': 'No'};
const _always = {
  'kind': 'allow_always',
  'optionId': 'persistent',
  'name': 'Allow once',
};
const _text = {'type': 'string', 'minLength': 2, 'maxLength': 12};

class _Agent extends FakeAcpTransport
    implements AcpLiveResponseTransport, AcpDecodedTransport {
  int replyCount = 0;
  int sequence = 0;

  @override
  Stream<AcpDecodedFrame> get incomingFrames => incoming.map(
    (bytes) => AcpDecodedFrame(
      message: jsonDecode(utf8.decode(bytes)) as Map<String, Object?>,
      byteLength: bytes.length,
      liveRequest: responseGeneration == null
          ? null
          : (generation: responseGeneration!, sequence: ++sequence),
    ),
  );

  @override
  int? responseGeneration = 1;

  @override
  bool tryWriteResponse(
    Map<String, Object?> response, {
    required AcpLiveRequest request,
    required int maxPayloadBytes,
  }) {
    unawaited(write(utf8.encode(jsonEncode(response))));
    return true;
  }

  @override
  Future<void> write(List<int> bytes) {
    if (jsonDecode(utf8.decode(bytes)) case {'result': _}) replyCount++;
    return super.write(bytes);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  AndroidFlutterLocalNotificationsPlugin.registerWith();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  // Pin the native boundaries the mocked Flutter channels cannot exercise.
  test(
    'Android keeps the receiver private and routing out of listener extras',
    () {
      final manifest = File('android/app/src/main/AndroidManifest.xml')
          .readAsStringSync();
      expect(
        manifest,
        matches(
          RegExp(
            r'<receiver\s+android:name="\.AcpNotificationReceiver"\s+android:exported="false"',
          ),
        ),
      );
      final source = File(
        'android/app/src/main/kotlin/xyz/depollsoft/monkeyssh/AcpNotificationReceiver.kt',
      ).readAsStringSync();
      expect(source, contains('setAuthenticationRequired(true)'));
      expect(
        source,
        contains('!lock.isKeyguardLocked && !lock.isDeviceLocked'),
      );
      expect(source, contains('PendingIntent.FLAG_ONE_SHOT'));
      expect(source, isNot(contains('PendingIntent.FLAG_UPDATE_CURRENT')));
      expect(source, isNot(contains('.extras.putString("payload"')));
    },
  );

  test('iOS rechecks data availability on the live application engine', () {
    final source = File('ios/Runner/AppDelegate.swift').readAsStringSync();
    expect(source, contains(_actions.name));
    expect(source, contains('UIApplication.shared.isProtectedDataAvailable'));
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    group(platform.name, () {
      final android = platform == TargetPlatform.android;
      late FakeAcpBridgeConnector connector;
      late AcpSessionManager manager;
      late AcpLifecycleService lifecycle;
      late LocalNotificationService service;
      late AcpSessionKey key;
      late _Agent agent;
      late List<Map<Object?, Object?>> shown;
      late List<AcpNotificationPayload> opened;
      late List<MethodCall> updates;
      late StreamController<MonkeyMuxSessionWindowState> windows;
      late bool authEnabled;
      late bool authKnownOff;
      late bool unlocked;
      late bool connected;
      late bool allowed;
      late bool nativeActions;
      late bool allowSecondChat;
      Map<String, Object?>? launch;
      Completer<bool>? unlockCheck;

      setUp(() async {
        debugDefaultTargetPlatformOverride = platform;
        final previous = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance = android
            ? AndroidFlutterLocalNotificationsPlugin()
            : IOSFlutterLocalNotificationsPlugin();
        authEnabled = false;
        allowSecondChat = false;
        authKnownOff = unlocked = connected = allowed = nativeActions = true;
        shown = [];
        opened = [];
        updates = [];
        windows = StreamController<MonkeyMuxSessionWindowState>.broadcast();
        addTearDown(windows.close);
        launch = null;
        unlockCheck = null;
        answerPermissionChannel((_) async => AppPermissionStatus.granted.name);
        messenger
          ..setMockMethodCallHandler(_plugin, (call) async {
            if (call.method == 'getNotificationAppLaunchDetails') return launch;
            if (call.method == 'getActiveNotifications') {
              return shown.isEmpty ? [] : [shown.last];
            }
            if (call.method == 'cancel') updates.add(call);
            if (call.method == 'show') shown.add(call.arguments as Map);
            return true;
          })
          ..setMockMethodCallHandler(_actions, (call) async {
            if (call.method == 'isDeviceUnlocked') {
              return unlockCheck == null ? unlocked : await unlockCheck!.future;
            }
            if (call.method == 'remove' || call.method == 'review') {
              updates.add(call);
              return null;
            }
            expect(call.method, 'show');
            if (nativeActions) shown.add(call.arguments as Map);
            return nativeActions;
          });
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        agent = _Agent();
        connector = FakeAcpBridgeConnector(
          transportFactory: (host, _, _, {required takeOver}) =>
              host == 7 ? agent : _Agent(),
        );
        manager = AcpSessionManager(
          connector: connector,
          recentSessions: AcpRecentSessionsService(SettingsService(database)),
          isProUnlocked: () => allowSecondChat,
        );
        service = LocalNotificationService();
        final subscription = service.acpNotificationTaps.listen(opened.add);
        lifecycle = AcpLifecycleService(
          sessionManager: manager,
          hasActiveSshSession: (_) => connected,
          notificationService: service,
          windowStates: windows.stream,
          isAuthEnabled: () async => authEnabled,
          isAuthUnconfigured: () => authKnownOff,
          resolveNotificationPrefs: (_) async =>
              HostNotificationPrefs(agentAttention: allowed),
          resolveHostLabel: (_) async => 'Private host',
          resolveMuxWindow: (_, _) => (sessionName: 'work', windowId: '@7'),
        )..start();
        addTearDown(() async {
          await subscription.cancel();
          await lifecycle.dispose();
          await manager.dispose();
          service.dispose();
          await database.close();
          messenger
            ..setMockMethodCallHandler(_actions, null)
            ..setMockMethodCallHandler(_plugin, null);
          FlutterLocalNotificationsPlatform.instance = previous;
          debugDefaultTargetPlatformOverride = null;
        });
        final started = await manager.startNewSession(
          hostId: 7,
          providerId: AcpBuiltinProviderIds.copilotCli,
          cwd: '/private',
        ) as AcpSessionLaunchStarted;
        key = started.key;
        connector.isTransportConnectedByBridge[key.bridgeId] = true;
        await lifecycle.handleBackground();
      });

      Future<(_Agent, AcpSessionKey)> startSecondChat(String provider) async {
        allowSecondChat = true;
        final started = await manager.startNewSession(
          hostId: 8,
          providerId: provider,
          cwd: '/other-private',
        ) as AcpSessionLaunchStarted;
        final second = started.key;
        connector.isTransportConnectedByBridge[second.bridgeId] = true;
        await pumpAcpEventLoop();
        return (connector.transports[second.bridgeId]! as _Agent, second);
      }

      Future<void> permission({
        Object id = 'private-wire-id',
        String tool = 'tool',
        String? kind = 'read',
        Map<String, Object?> rawInput = const {'path': '/Private/file.txt'},
        List<Map<String, Object?>> options = const [_always, _allow, _deny],
      }) async {
        agent.request(id, 'session/request_permission', {
          'sessionId': key.acpSessionId,
          'toolCall': {
            'toolCallId': tool,
            'kind': ?kind,
            'title': 'Private title',
            'rawInput': rawInput,
          },
          'options': options,
        });
        await pumpAcpEventLoop();
      }

      Future<void> question({
        Object id = 'question',
        Map<String, Object?> fields = const {'note': _text},
        Map<String, Object?> schema = const {},
      }) async {
        agent.request(id, 'elicitation/create', {
          'sessionId': key.acpSessionId,
          'mode': 'form',
          'message': 'Private question',
          'requestedSchema': {
            'type': 'object',
            'properties': fields,
            'required': fields.keys.toList(),
            ...schema,
          },
        });
        await pumpAcpEventLoop();
      }

      AcpNotificationPayload latest() =>
          AcpNotificationPayload.decode(shown.last['payload']! as String)!;

      void expectButtons(AcpNotificationButtons buttons) {
        if (android) {
          expect(shown.last['answers'], {
            for (final answer in buttons.answers) answer.id: answer.label,
          });
        } else {
          expect(
            shown.last['platformSpecifics'],
            containsPair('categoryIdentifier', buttons.category),
          );
          final category = AcpNotificationButtons.categories.singleWhere(
            (c) => c.identifier == buttons.category,
          );
          expect(category.actions.map((a) => a.identifier), [
            for (final answer in buttons.answers) answer.id,
            'acp.open',
          ]);
          for (final action in category.actions) {
            expect(
              action.options,
              containsAll([
                DarwinNotificationActionOption.authenticationRequired,
                DarwinNotificationActionOption.foreground,
              ]),
            );
            if (action.identifier == 'acp.reply') {
              expect(action.buttonTitle, 'Send');
            }
          }
        }
      }

      // Inject the actual native callbacks, including the Android distinction
      // between a private receiver and the externally launchable activity.
      Future<void> tap(
        String? action, {
        AcpNotificationPayload? target,
        String? input,
        bool foreground = false,
      }) async {
        final payload = target ?? latest();
        final receiver = android && !foreground;
        final channel = receiver ? _actions : _plugin;
        final call = MethodCall(
          receiver ? 'answer' : 'didReceiveNotificationResponse',
          {
            if (receiver)
              'id': acpNotificationIdFor(payload)
            else
              'notificationId': acpNotificationIdFor(payload),
            if (receiver) 'action': action else 'actionId': action,
            'input': input,
            'payload': payload.encode(),
            'notificationResponseType': action == null ? 0 : 1,
          },
        );
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(call),
          null,
        );
        await pumpAcpEventLoop();
      }

      for (final (button, option) in [
        ('acp.allow', 'single'),
        ('acp.deny', 'refuse'),
      ]) {
        test(
          '$button sends the one-time option once without navigating',
          () async {
            await permission();
            expectButtons(AcpNotificationButtons.permission);
            expect(shown.single['body'], 'Read');
            expect(jsonEncode(shown.single), isNot(contains('Private')));
            expect(latest().encode(), isNot(contains('private-wire-id')));
            await tap(button);
            expect(opened, isEmpty);
            expect(agent.responses['private-wire-id']!['result'], {
              'outcome': {'outcome': 'selected', 'optionId': option},
            });
            await tap('acp.deny');
            expect(opened, isEmpty);
            expect(agent.responses['private-wire-id']!['result'], {
              'outcome': {'outcome': 'selected', 'optionId': option},
            });
          },
        );
      }

      test(
        'destructive and external operations require exact in-app review',
        () async {
          for (final kind in ['execute', 'delete', 'move', 'edit', 'fetch']) {
            await permission(id: kind, kind: kind);
            expectButtons(AcpNotificationButtons.review);
            final payload = latest();
            expect(jsonEncode(shown.last), isNot(contains('Private')));
            await tap('acp.allow');
            if (android) await tap('acp.open', foreground: true);
            expect(opened.last, payload);
            expect(
              lifecycle.takeNotificationCard(key, payload.requestRef!),
              contains('s:$kind#'),
            );
          }
          await permission(rawInput: const {'command': 'Private command'});
          expectButtons(AcpNotificationButtons.review);
          expect(jsonEncode(shown.last), isNot(contains('Private')));
          expect(agent.responses, isEmpty);
        },
      );

      test(
        'same agent on another host disarms an approval during unlock',
        () async {
          await permission();
          final first = latest();
          expectButtons(AcpNotificationButtons.permission);
          unlockCheck = Completer<bool>();
          final answering = tap('acp.allow', target: first);
          await pumpAcpEventLoop();
          final (other, otherKey) = await startSecondChat(key.providerId);
          if (android) {
            expect(updates.single.method, 'review');
            expect(
              updates.single.arguments,
              containsPair('reference', first.requestRef),
            );
          } else {
            expectButtons(AcpNotificationButtons.review);
          }
          other.request('second', 'session/request_permission', {
            'sessionId': otherKey.acpSessionId,
            'toolCall': {
              'toolCallId': 'other',
              'kind': 'read',
              'title': 'Private second task',
              'rawInput': {'path': '/Private/second.txt'},
            },
            'options': [_allow, _deny],
          });
          await pumpAcpEventLoop();
          final second = latest();
          expectButtons(AcpNotificationButtons.review);
          expect(second.hostId, otherKey.hostId);
          expect(shown.last['title'], shown.first['title']);
          expect(shown.last['body'], shown.first['body']);
          expect(jsonEncode(shown), isNot(contains('Private')));
          unlockCheck!.complete(true);
          await answering;
          await tap('acp.deny', target: second);
          if (android) {
            await tap('acp.open', target: first, foreground: true);
            await tap('acp.open', target: second, foreground: true);
          }
          expect(opened, [first, second]);
          expect(
            lifecycle.takeNotificationCard(key, first.requestRef!),
            contains('s:private-wire-id#'),
          );
          expect(
            lifecycle.takeNotificationCard(otherKey, second.requestRef!),
            contains('s:second#'),
          );
          expect(agent.responses, isEmpty);
          expect(other.responses, isEmpty);
        },
      );

      test('ambiguous questions do not accept a private reply', () async {
        await startSecondChat(key.providerId);
        await question();
        expectButtons(AcpNotificationButtons.review);
        await tap('acp.reply', input: 'Private text');
        expect(jsonEncode(shown), isNot(contains('Private')));
        expect(agent.responses, isEmpty);
      });

      test(
        'two questions in one chat require opening the intended card',
        () async {
          await question(id: 1);
          final first = latest();
          await question(id: 2);
          expectButtons(AcpNotificationButtons.review);
          final second = latest();
          await tap('acp.reply', target: first, input: 'first');
          await tap('acp.reply', target: second, input: 'second');
          expect(agent.responses, isEmpty);
          expect(
            lifecycle.takeNotificationCard(key, second.requestRef!),
            contains('n:2#'),
          );
        },
      );

      test('different agent labels keep a single search actionable', () async {
        await startSecondChat(AcpBuiltinProviderIds.openCode);
        await permission(kind: 'search');
        expectButtons(AcpNotificationButtons.permission);
        await tap('acp.allow');
        expect(agent.replyCount, 1);
        expect(opened, isEmpty);
      });

      test('Open focuses the exact card among simultaneous requests', () async {
        await permission(id: 1);
        final old = latest();
        await permission(id: '1');
        expectButtons(AcpNotificationButtons.review);
        await tap('acp.allow', target: old);
        expect(agent.responses, isEmpty);
        expect(
          lifecycle.takeNotificationCard(key, old.requestRef!),
          contains('n:1#'),
        );
        opened.clear();
        await tap('acp.open', foreground: true);
        final uri = Uri.parse(buildAcpNotificationLocation(opened.single));
        expect(uri.queryParameters['tmuxWindowId'], '@7');
        final reference = uri.queryParameters[acpNotificationRequestQueryKey]!;
        expect(reference, latest().requestRef);
        final pending = manager.state
            .byKeyValue(key.value)!
            .pendingPermissions
            .last;
        expect(
          lifecycle.takeNotificationCard(key, reference),
          'session:${key.acpSessionId}:${pending.requestKey}',
        );
        expect(lifecycle.takeNotificationCard(key, reference), isNull);
        expect(agent.responses, isEmpty);
      });

      test(
        'a resolved request cannot navigate to another pending card',
        () async {
          await permission(id: 1);
          final older = latest();
          await permission(id: 2, kind: 'search');
          final newer = latest();
          agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': 2});
          await pumpAcpEventLoop();
          expect(updates.single.method, android ? 'remove' : 'cancel');
          if (android) {
            expect(
              updates.single.arguments,
              containsPair('reference', newer.requestRef),
            );
          }
          final remaining = latest();
          expect(
            remaining.requestRef,
            isNot(anyOf(older.requestRef, newer.requestRef)),
          );
          await tap('acp.open', target: newer, foreground: true);
          await tap(null, target: newer, foreground: true);
          expect(opened, isEmpty);
          await tap('acp.deny', target: remaining);
          expect(agent.responses.keys, [1]);
        },
      );

      test('removing an older card cannot remove its replacement', () async {
        await permission(id: 1);
        final older = latest();
        await permission(id: 2, kind: 'search');
        final newer = latest();
        agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': 1});
        await pumpAcpEventLoop();
        if (android) {
          expect(
            updates.single.arguments,
            containsPair('reference', older.requestRef),
          );
        } else {
          expect(updates, isEmpty);
        }
        await tap('acp.allow', target: newer);
        expect(agent.responses.keys, [2]);
      });

      test('app lock removes buttons and forbids a pending reply', () async {
        await question();
        final original = latest();
        await lifecycle.handleAuthLocked();
        await pumpAcpEventLoop();
        if (android) {
          expect(updates.first.method, 'review');
          expect(
            updates.first.arguments,
            containsPair('reference', original.requestRef),
          );
        } else {
          expectButtons(AcpNotificationButtons.review);
        }
        await tap('acp.reply', target: original, input: 'yes');
        expect(agent.replyCount, 0);
      });

      test('closure of the originating window retires the alert', () async {
        await permission();
        windows.add(
          MonkeyMuxSessionWindowState(
            hostId: key.hostId,
            sessionName: 'work',
            closedWindowIds: const {'@7'},
            closedBridgeIds: {key.bridgeId},
          ),
        );
        await pumpAcpEventLoop();
        await tap('acp.allow');
        await tap('acp.open', foreground: true);
        expect(updates.single.method, android ? 'remove' : 'cancel');
        expect(opened, isEmpty);
        expect(agent.responses, isEmpty);
      });

      test(
        'only known tool kinds and permission options offer answers',
        () async {
          for (final kind in [
            null,
            'other',
            'think',
            'switch_mode',
            'Private kind',
          ]) {
            await permission(id: 'kind-$kind', kind: kind);
            expectButtons(AcpNotificationButtons.review);
            expect(shown.last['body'], isNot(contains('Private')));
          }
          await permission(
            options: const [
              _allow,
              {'kind': 'allow_session', 'optionId': 'session', 'name': 'Deny'},
            ],
          );
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.deny');
          expect(agent.responses, isEmpty);
        },
      );

      test('Reply submits only the expected, validated text field', () async {
        await question();
        expectButtons(AcpNotificationButtons.input);
        await tap('acp.reply', input: '  yes  ');
        expect(agent.responses['question']!['result'], {
          'action': 'accept',
          'content': {'note': '  yes  '},
        });
        expect(agent.methods, isNot(contains('session/prompt')));
        expect(opened, isEmpty);
        expect(jsonEncode(shown.single), isNot(contains('Private')));
        expect(jsonEncode(shown.single), isNot(contains('yes')));
      });

      test(
        'unknown root constraints and invalid bounds require review',
        () async {
          await question(
            schema: {
              'not': {
                'const': {'note': 'yes'},
              },
            },
          );
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.reply', input: 'yes');
          for (final bound in [-1, 1.5, null, '12', 0]) {
            await question(
              id: 'bound-$bound',
              fields: {
                'note': {'type': 'string', 'maxLength': bound},
              },
            );
            expectButtons(AcpNotificationButtons.review);
            await tap('acp.reply', input: 'yes');
          }
          expect(agent.responses, isEmpty);
        },
      );

      test(
        'a new channel generation cannot take the previous answer',
        () async {
          await permission();
          final approval = latest();
          await question();
          agent.responseGeneration = 2;
          await tap('acp.allow', target: approval);
          await tap('acp.reply', input: 'yes');
          expect(agent.responses, isEmpty);
          if (!android) expect(opened, [approval, latest()]);
        },
      );

      test('invalid text and complex questions cannot send', () async {
        for (final value in [null, '', '  ', 'a', 'more than twelve']) {
          await question(id: 'value-$value');
          await tap('acp.reply', input: value);
        }
        for (final fields in [
          {'note': _text, 'second': _text},
          {
            'note': {..._text, 'pattern': '.*'},
          },
          {
            'note': {..._text, 'format': 'password'},
          },
          {
            'note': {
              ..._text,
              'enum': ['yes', 'no'],
            },
          },
          {
            'note': {'type': 'boolean'},
          },
        ]) {
          await question(id: 'fields-${shown.length}', fields: fields);
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.reply', input: 'yes');
        }
        expect(agent.responses, isEmpty);
      });

      test(
        'permission ambiguity, warnings and policy options require review',
        () async {
          for (final options in [
            [_always],
            [
              _allow,
              {..._always, 'optionId': 'single'},
            ],
            [
              _allow,
              {..._allow, 'optionId': 'second'},
            ],
            [
              {'name': 'Deny', 'optionId': 'no-kind'},
            ],
            [
              {
                ..._allow,
                '_meta': {
                  'agy.security.warning': {'title': 'warning'},
                },
              },
            ],
          ]) {
            await permission(id: shown.length, options: options);
            expectButtons(AcpNotificationButtons.review);
            await tap('acp.allow');
          }
          await permission(tool: 'interaction_question');
          expectButtons(AcpNotificationButtons.review);
          expect(agent.responses, isEmpty);
        },
      );

      test(
        'app lock at posting permanently limits the notification to Open',
        () async {
          authEnabled = true;
          await permission();
          expectButtons(AcpNotificationButtons.review);
          authEnabled = false;
          await tap('acp.allow');
          if (!android) expect(opened.single, latest());
          expect(agent.responses, isEmpty);
        },
      );

      for (final guard in [
        'auth enabled',
        'auth unknown',
        'device locked',
        'no SSH',
        'no transport',
        'muted',
      ]) {
        test('$guard after posting prevents both approval and reply', () async {
          await permission();
          final approval = latest();
          await question();
          switch (guard) {
            case 'auth enabled':
              authEnabled = true;
            case 'auth unknown':
              authKnownOff = false;
            case 'device locked':
              unlocked = false;
            case 'no SSH':
              connected = false;
            case 'no transport':
              connector.isTransportConnectedByBridge[key.bridgeId] = false;
            case 'muted':
              allowed = false;
          }
          await tap('acp.allow', target: approval);
          await tap('acp.reply', input: 'yes');
          expect(agent.responses, isEmpty);
          if (!android) expect(opened, [approval, latest()]);
        });
      }

      test('withdrawal while checking unlock and reused ids never redirect a decision', () async {
        await permission();
        final old = latest();
        unlockCheck = Completer<bool>();
        final tapFuture = tap('acp.allow');
        await pumpAcpEventLoop();
        agent.notify(kAcpPeerRequestResolvedMethod, {
          'requestId': 'private-wire-id',
        });
        await pumpAcpEventLoop();
        await permission();
        expect(latest().requestRef, isNot(old.requestRef));
        unlockCheck!.complete(true);
        await tapFuture;
        await tap('acp.allow', target: old);
        expect(agent.responses, isEmpty);
      });

      test('an expired request stays available only in the app', () async {
        await permission();
        final sent = await time.withClock(
          time.Clock.fixed(DateTime.now().add(const Duration(minutes: 11))),
          () =>
              service.onAcpAction!(latest(), AcpNotificationAction.allow, null),
        );
        expect(sent, isFalse);
        expect(agent.responses, isEmpty);
        expect(
          lifecycle.takeNotificationCard(key, latest().requestRef!),
          isNotNull,
        );
      });

      test(
        'concurrent decisions claim only the exact pending request',
        () async {
          await permission(id: 1);
          await permission(id: '1', kind: 'search');
          await Future.wait([
            service.onAcpAction!(latest(), AcpNotificationAction.allow, null),
            service.onAcpAction!(latest(), AcpNotificationAction.deny, null),
          ]);
          expect(agent.replyCount, 1);
          expect(agent.responses.keys, ['1']);
        },
      );

      test(
        'an unsequenced bridge permits only Open for approvals and replies',
        () async {
          agent.responseGeneration = null;
          await permission();
          final approval = latest();
          expectButtons(AcpNotificationButtons.review);
          await question();
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.allow', target: approval);
          await tap('acp.reply', input: 'yes');
          expect(agent.responses, isEmpty);
        },
      );

      test('an inactive writer only offers Open', () async {
        connector.isTransportConnectedByBridge[key.bridgeId] = false;
        await permission();
        expectButtons(AcpNotificationButtons.review);
        connector.isTransportConnectedByBridge[key.bridgeId] = true;
        await tap('acp.deny');
        expect(agent.responses, isEmpty);
        if (!android) expect(opened.single, latest());
      });

      test('wrong session, kind, action or window never answers', () async {
        await permission();
        final p = latest();
        for (final change in [
          {'bridgeId': 'other'},
          {'hostId': 10},
          {'providerId': 'other'},
          {'acpSessionId': 'other'},
          {'kind': 'input'},
          {'tmuxWindowId': '@9'},
          {'requestRef': null},
        ]) {
          final forged = AcpNotificationPayload.decode(
            jsonEncode({...jsonDecode(p.encode()) as Map, ...change}),
          );
          expect(forged, isNotNull);
          await tap('acp.allow', target: forged);
        }
        await tap('acp.always');
        await tap('acp.reply', input: 'yes');
        expect(agent.responses, isEmpty);
      });

      test(
        'cold launch discards the answer and keeps the destination',
        () async {
          const p = AcpNotificationPayload(
            kind: AcpNotificationKind.input,
            hostId: 7,
            providerId: 'agent',
            bridgeId: 'bridge',
            acpSessionId: 'session',
            requestRef: '11111111-2222-3333-4444-555555555555',
          );
          launch = {
            'notificationLaunchedApp': true,
            'notificationResponse': {
              'notificationId': acpNotificationIdFor(p),
              'payload': p.encode(),
              'notificationResponseType': 1,
              'actionId': 'acp.reply',
              'input': 'sensitive',
            },
          };
          expect(await service.consumeLaunchAcpNotification(), p);
          expect(await service.consumeLaunchAcpNotification(), isNull);
          expect(agent.responses, isEmpty);
        },
      );

      if (android) {
        test(
          'a recreated activity on the SSH engine opens a request once',
          () async {
            await permission();
            final payload = latest();
            launch = {
              'notificationLaunchedApp': true,
              'notificationResponse': {
                'notificationId': acpNotificationIdFor(payload),
                'payload': payload.encode(),
                'notificationResponseType': 1,
                'actionId': 'acp.allow',
              },
            };
            await service.checkForAcpActivityTap();
            await pumpAcpEventLoop();
            expect(updates.single.method, 'remove');
            expect(
              updates.single.arguments,
              containsPair('reference', payload.requestRef),
            );
            final completion = AcpNotificationPayload(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              kind: AcpNotificationKind.completion,
            );
            await tap(null, target: completion, foreground: true);
            await service.checkForAcpActivityTap();
            await pumpAcpEventLoop();
            expect(opened, [payload, completion]);
            expect(agent.responses, isEmpty);
          },
        );

        test('older Android and activity intents only open the chat', () async {
          nativeActions = false;
          await permission();
          final details = shown.single['platformSpecifics']! as Map;
          final actions = details['actions']! as List;
          expect(actions.single, containsPair('id', 'acp.open'));
          expect(actions.single, containsPair('showsUserInterface', true));
          await tap('acp.allow', foreground: true);
          expect(opened.single, latest());
          expect(agent.responses, isEmpty);
        });
      }
    });
  }
}
