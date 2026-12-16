import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart' as time;
import 'package:collection/collection.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';
import 'package:monkeyssh/domain/services/acp_lifecycle_service.dart';
import 'package:monkeyssh/domain/services/acp_notification_buttons.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/agent_notification_privacy.dart';
import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_background_message.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:notification_privacy/notification_privacy.dart';

import '../../helpers/acp_elicitation_fixtures.dart';
import '../../helpers/acp_test_fakes.dart';
import '../../helpers/permission_channel_test_helper.dart';

// Pause only the edit's query. Consent and the unlock callback must be able
// to finish independently, as they can with already-loaded settings.
class _PausedRouteRead extends QueryInterceptor {
  _PausedRouteRead(this.index);

  int index;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (--index == 0) {
      started.complete();
      await release.future;
    }
    return executor.runSelect(statement, args);
  }
}

class _PausedHostReset extends SettingsService {
  _PausedHostReset(super.db);

  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<String?> getString(String key) async {
    final value = await super.getString(key);
    if (key == SettingKeys.pushPreviewHostResets &&
        value != null &&
        !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return value;
  }
}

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
  _Agent({super.onRequest});

  bool refuseWrite = false;
  bool holdReceipt = false;
  bool inlineReceipt = false;
  void Function()? receipt;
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
    void Function()? onAccepted,
  }) {
    if (refuseWrite) return false;
    unawaited(write(utf8.encode(jsonEncode(response))));
    if (holdReceipt) {
      receipt = onAccepted;
    } else if (inlineReceipt) {
      onAccepted?.call();
    } else if (onAccepted != null) {
      scheduleMicrotask(onAccepted);
    }
    return true;
  }

  @override
  Future<void> write(List<int> bytes) {
    if (jsonDecode(utf8.decode(bytes)) case {'result': _}) replyCount++;
    return super.write(bytes);
  }
}

// Exercise the real detached-turn monitor. Only the worker handoff is
// controlled, without depending on the speed of a provider or SSH server.
class _PausedHistory implements AcpHistoryLoad {
  final started = Completer<void>();
  final resume = Completer<void>();
  bool running = true;
  bool empty = false;
  bool direct = false;
  bool surrounding = false;
  late AcpHistoryTimelineHandler deliver;
  Future<void>? _completion;

  @override
  Future<void> finish() => _completion ??= _finish();

  Future<void> _finish() async {
    started.complete();
    await resume.future;
    final history = AcpTimelineBuilder(recordTimestamps: false);
    if (surrounding) {
      for (final id in ['A', 'B']) {
        history.apply(
          AcpContentChunkUpdate(
            kind: 'agent_message_chunk',
            messageId: id,
            content: AcpTextContent(id),
          ),
          createSnapshot: false,
        );
      }
    } else if (!empty) {
      history.apply(
        const AcpContentChunkUpdate(
          kind: 'agent_message_chunk',
          content: AcpTextContent('Provider history'),
        ),
        createSnapshot: false,
      );
    }
    deliver(history, empty ? 0 : 1);
  }

  Future<void> start() async {
    running = false;
    await started.future.timeout(const Duration(seconds: 5));
  }

  Future<void> handOver() async {
    resume.complete();
    await finish();
    await pumpAcpEventLoop();
    await pumpAcpEventLoop();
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
      expect(source, contains('.notify(reference, id, builder.build())'));
      expect(source, contains('it.tag == reference'));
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
      late AppDatabase database;
      late AcpLifecycleService lifecycle;
      late LocalNotificationService service;
      late AcpSessionKey key;
      late _Agent agent;
      _PausedHistory? history;
      late DateTime now;
      late List<Map<Object?, Object?>> shown;
      late List<AcpNotificationPayload> opened;
      late List<MethodCall> updates;
      late StreamController<MonkeyMuxSessionWindowState> windows;
      late bool authEnabled;
      late bool authKnownOff;
      late bool unlocked;
      List<Map<String, Object?>>? visible;
      late bool connected;
      late bool allowed;
      late bool nativeActions;
      late bool allowSecondChat;
      late AgentAlertOptions options;
      late int revision;
      late bool prefsFail;
      Map<String, Object?>? launch;
      Completer<bool>? unlockCheck;
      Completer<void>? unlockStarted;
      Completer<void>? prefsGate;
      NotificationRoute route(int port) => NotificationRoute([
        (
          hostname: 'demo.example',
          port: port,
          username: 'dev',
          jumpHostId: null,
        ),
      ]);

      setUp(() async {
        debugDefaultTargetPlatformOverride = platform;
        final previous = FlutterLocalNotificationsPlatform.instance;
        FlutterLocalNotificationsPlatform.instance = android
            ? AndroidFlutterLocalNotificationsPlugin()
            : IOSFlutterLocalNotificationsPlugin();
        authEnabled = false;
        allowSecondChat = false;
        revision = 0;
        prefsFail = false;
        prefsGate = null;
        options = const AgentAlertOptions(
          epoch: 'test-epoch',
          quickReply: true,
        );
        authKnownOff = unlocked = connected = allowed = nativeActions = true;
        FlutterSecureStorage.setMockInitialValues({});
        visible = null;
        shown = [];
        opened = [];
        updates = [];
        windows = StreamController<MonkeyMuxSessionWindowState>.broadcast();
        addTearDown(windows.close);
        launch = null;
        unlockCheck = null;
        unlockStarted = null;
        answerPermissionChannel((_) async => AppPermissionStatus.granted.name);
        messenger
          ..setMockMethodCallHandler(_plugin, (call) async {
            if (call.method == 'getNotificationAppLaunchDetails') return launch;
            if (call.method == 'getActiveNotifications') {
              return visible ?? (shown.isEmpty ? [] : [shown.last]);
            }
            if (call.method == 'cancel') updates.add(call);
            if (call.method == 'show') shown.add(call.arguments as Map);
            return true;
          })
          ..setMockMethodCallHandler(_actions, (call) async {
            if (call.method == 'isDeviceUnlocked') {
              if (unlockStarted case final started? when !started.isCompleted) {
                started.complete();
              }
              return unlockCheck == null ? unlocked : await unlockCheck!.future;
            }
            if (call.method == 'remove' || call.method == 'review') {
              updates.add(call);
              return nativeActions;
            }
            expect(call.method, 'show');
            if (nativeActions) shown.add(call.arguments as Map);
            return nativeActions;
          });
        database = AppDatabase.forTesting(NativeDatabase.memory());
        agent = _Agent();
        history = null;
        connector = FakeAcpBridgeConnector(
          metadataBuilder: (id) => fakeAcpBridgeMetadata(
            id,
            provider:
                connector.runningLabels[id] ?? connector.defaultProviderLabel,
            inFlightTurnCount: id == 'worker-test' && history?.running == true
                ? 1
                : 0,
          ),
          transportFactory: (host, _, _, {required takeOver}) =>
              host == 7 ? agent : _Agent(),
        );
        now = DateTime.now();
        manager = AcpSessionManager(
          detachedTurnPollInterval: const Duration(milliseconds: 20),
          clock: () => now,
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
          readOptions: () async => options,
          privacyRevision: () => revision,
          strictPreferences: (_) async {
            if (prefsFail) throw StateError('unavailable');
            return HostNotificationPrefs(agentAttention: allowed);
          },
          isAuthEnabled: () async => authEnabled,
          isAuthUnconfigured: () => authKnownOff,
          resolveNotificationPrefs: (_) async {
            if (prefsGate case final gate?) await gate.future;
            return HostNotificationPrefs(agentAttention: allowed);
          },
          resolveHostLabel: (_) async => 'Private host',
          resolveMuxWindow: (_, _) =>
              (sessionName: 'work', windowId: '@7', route: route(22)),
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
        String message = 'Which color should I use?',
        Map<String, Object?> fields = const {'note': _text},
        Map<String, Object?> schema = const {},
      }) async {
        agent.request(id, 'elicitation/create', {
          'sessionId': key.acpSessionId,
          'mode': 'form',
          'message': message,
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
            'acp.open',
            for (final answer in buttons.answers) answer.id,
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

      test('permissions never grant or deny from an alert, even with quick replies', () async {
        for (final kind in ['read', 'search']) {
          await permission(id: kind, kind: kind);
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.allow');
          await tap('acp.deny');
          expect(agent.responses, isEmpty);
          expect(jsonEncode(shown.last), isNot(contains('Private')));
        }
      });

      for (final policy in ['private', 'preview', 'quick reply']) {
        test('question presentation respects $policy', () async {
          options = AgentAlertOptions(
            epoch: policy == 'private' ? null : 'test',
            quickReply: policy == 'quick reply',
          );
          await question();
          expectButtons(
            options.quickReply
                ? AcpNotificationButtons.input
                : AcpNotificationButtons.review,
          );
          expect(
            (shown.single[android ? 'question' : 'body'] as String?) ==
                'Which color should I use?',
            options.previews,
          );
          expect(latest().encode().contains('Which color'), isFalse);
          await tap('acp.reply', input: 'yes');
          expect(agent.replyCount, options.quickReply ? 1 : 0);
        });
      }

      for (final reason in [
        'PIN',
        'mute',
        'read failure',
        'opt out',
        'changed twice',
      ]) {
        test('rechecks $reason during device unlock', () async {
          await question();
          final original = latest();
          unlockCheck = Completer<bool>();
          final submitted = tap('acp.reply', input: 'yes');
          await pumpAcpEventLoop();
          switch (reason) {
            case 'PIN':
              authEnabled = true;
            case 'mute':
              allowed = false;
            case 'read failure':
              prefsFail = true;
            case 'opt out':
              options = const AgentAlertOptions();
            case 'changed twice':
              revision += 2;
          }
          unlockCheck!.complete(true);
          await submitted;
          // Foreground Apple callbacks route asynchronously after the native
          // completion handler returns.
          await pumpAcpEventLoop();
          expect(agent.responses, isEmpty);
          if (!android) expect(opened, [original]);
        });
      }

      test(
        'deferred host reset during posting cannot deadlock enrollment cleanup',
        () async {
          await question();
          final original = latest();
          final settings = _PausedHostReset(database);
          final container = ProviderContainer(
            overrides: [
              settingsServiceProvider.overrideWithValue(settings),
              agentAlertReaderProvider.overrideWithValue(() async => options),
            ],
          );
          addTearDown(container.dispose);
          messenger.setMockMethodCallHandler(
            notificationPrivacyChannel,
            (_) async => true,
          );
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              notificationPrivacyChannel,
              null,
            ),
          );
          final privacy = container.read(agentAlertOptionsProvider.notifier);
          await privacy.refresh();
          await pumpAcpEventLoop();
          await settings.setString(
            SettingKeys.pushPreviewHostResets,
            jsonEncode([key.hostId]),
          );
          final post = service.showAcpNotification(
            notificationId: acpNotificationIdFor(original),
            title: 'Agent input',
            body: 'Review in chat',
            payload: original,
            preview: 'Which color should I use?',
            buttons: AcpNotificationButtons.input,
            canPreview: () async => (await privacy.read(key.hostId)).previews,
          );
          await settings.started.future;
          final clearing = Completer<void>();
          privacy.clearDelivered = (id) {
            final reset = service.requireAcpReview(original);
            clearing.complete();
            return reset;
          };
          var saved = false;
          final edit = privacy.changeEnrollment(
            key.hostId,
            () async => saved = true,
          );
          await clearing.future;
          settings.release.complete();
          await Future.wait([post, edit]).timeout(const Duration(seconds: 3));
          expect(saved, isTrue);
          expect(service.pendingNotificationOperationCount, 0);
          expectButtons(AcpNotificationButtons.review);
          expect(
            shown
                .skip(1)
                .any(
                  (record) =>
                      record[android ? 'question' : 'body'] ==
                      'Which color should I use?',
                ),
            isFalse,
          );
        },
      );

      for (final edit in ['full', 'fields', 'unrelated']) {
        test('gateway edit during unlock pauses dispatch for $edit', () async {
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(database),
              agentAlertReaderProvider.overrideWithValue(() async => options),
            ],
          );
          addTearDown(container.dispose);
          final privacy = container.read(agentAlertOptionsProvider.notifier);
          final repo = HostRepository(
            database,
            SecretEncryptionService.forTesting(),
            alertPreferences: privacy,
          );
          Future<int> add(int id, {int? via}) => repo.insert(
            HostsCompanion.insert(
              id: Value(id),
              label: 'Demo',
              hostname: 'demo.example',
              username: 'dev',
              jumpHostId: Value(via),
            ),
          );
          final gateway = await add(1);
          final other = await add(2);
          await add(key.hostId, via: gateway);
          final host = (await repo.getById(
            edit == 'unrelated' ? other : gateway,
          ))!;
          await lifecycle.dispose();
          lifecycle = AcpLifecycleService(
            sessionManager: manager,
            hasActiveSshSession: (_) => true,
            notificationService: service,
            privacy: privacy,
            strictPreferences: repo.getNotificationPrefs,
            isAuthEnabled: () async => false,
            isAuthUnconfigured: () => true,
            resolveMuxWindow: (_, _) => (
              sessionName: 'work',
              windowId: '@7',
              route: NotificationRoute([
                (
                  hostname: 'demo.example',
                  port: 22,
                  username: 'dev',
                  jumpHostId: gateway,
                ),
                (
                  hostname: 'demo.example',
                  port: 22,
                  username: 'dev',
                  jumpHostId: null,
                ),
              ]),
            ),
          )..start();
          await lifecycle.handleBackground();
          await pumpAcpEventLoop();
          await question();
          expectButtons(AcpNotificationButtons.input);
          unlockCheck = Completer<bool>();
          unlockStarted = Completer<void>();
          final submitted = tap('acp.reply', input: 'blue');
          await unlockStarted!.future;
          // Full update pauses on the first read. The field update pauses on
          // the following read of the dependent host IDs.
          final gate = _PausedRouteRead(edit == 'fields' ? 2 : 1);
          final updating = database.runWithInterceptor(
            () => edit == 'fields'
                ? repo.updateFields(
                    host.id,
                    const HostsCompanion(port: Value(2222)),
                  )
                : repo.update(host.copyWith(port: 2222)),
            interceptor: gate,
          );
          await gate.started.future;
          try {
            unlockCheck!.complete(true);
            await submitted;
            await pumpAcpEventLoop();
            expect(agent.replyCount, edit == 'unrelated' ? 1 : 0);
          } finally {
            gate.release.complete();
            await updating;
          }
          expect(
            privacy.enrollmentRevisionFor(key.hostId) != 0,
            edit != 'unrelated',
          );
        });
      }

      test('a vague question cannot be answered from the alert', () async {
        await question(message: 'What should I do next?');
        expectButtons(AcpNotificationButtons.review);
        await tap('acp.reply', input: 'yes');
        expect(agent.replyCount, 0);
      });

      for (final (caseName, prompt) in [
        (
          'deployment context',
          'Which environment should I deploy to for the project?',
        ),
        ('deployment verb', 'Which project should I deploy to?'),
        ('trailing verb', 'Which store should I build?'),
        ('leading verb', 'How should I build the store?'),
        ('secondary subject', 'Which store do you prefer for this project?'),
      ]) {
        test('$caseName cannot unlock a direct answer', () async {
          await question(message: prompt);
          expect(shown.single[android ? 'question' : 'body'] == prompt, isTrue);
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.reply', input: 'blue');
          expect(agent.replyCount, 0);
        });
      }

      for (final (caseName, prompt) in [
        ('test execution', 'How should I run the test?'),
        ('identity', '¿Cuál es el nombre?'),
        ('unseen context', 'Is that okay with you'),
        ('operational decision', '¿Qué entorno quieres usar?'),
        ('confirmation', '次の変更を確認しますか'),
      ]) {
        test('$caseName requires review even for one plain field', () async {
          await question(message: prompt);
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.reply', input: 'blue');
          expect(agent.replyCount, 0);
        });
      }

      test('only a complete plain question may be displayed', () async {
        for (final text in [
          'What is your password?',
          'Can I update the project?',
          'Should I proceed?',
          'Run a command?',
          'Which file /path?',
          'Which color should I use?\n',
          'Which ${'color ' * 25}should I use?',
        ]) {
          await question(id: shown.length, message: text);
          expectButtons(AcpNotificationButtons.review);
          expect(jsonEncode(shown.last).contains(text), isFalse);
          agent.notify(kAcpPeerRequestResolvedMethod, {
            'requestId': shown.length - 1,
          });
          await pumpAcpEventLoop();
        }
      });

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

      test('switching hosts during unlock cannot redirect a reply', () async {
        await question();
        final first = latest();
        expectButtons(AcpNotificationButtons.input);
        unlockCheck = Completer<bool>();
        final answering = tap('acp.reply', target: first, input: 'yes');
        await pumpAcpEventLoop();
        final (other, otherKey) = await startSecondChat(key.providerId);
        other.request('question', 'elicitation/create', {
          'sessionId': otherKey.acpSessionId,
          'mode': 'form',
          'message': 'Which theme should I use?',
          'requestedSchema': {
            'type': 'object',
            'properties': {'note': _text},
            'required': ['note'],
          },
        });
        await pumpAcpEventLoop();
        final second = latest();
        expectButtons(AcpNotificationButtons.review);
        expect(second.hostId, otherKey.hostId);
        unlockCheck!.complete(true);
        await answering;
        expect(
          lifecycle.takeNotificationCard(key, first.requestRef!),
          contains('s:question#'),
        );
        expect(
          lifecycle.takeNotificationCard(otherKey, second.requestRef!),
          contains('s:question#'),
        );
        expect(agent.responses, isEmpty);
        expect(other.responses, isEmpty);
      });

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

      test(
        'different agent labels keep one safe question actionable',
        () async {
          await startSecondChat(AcpBuiltinProviderIds.openCode);
          await question();
          expectButtons(AcpNotificationButtons.input);
          await tap('acp.reply', input: 'yes');
          expect(agent.replyCount, 1);
          expect(opened, isEmpty);
        },
      );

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
          expect(opened, [newer]);
          expect(manager.reviewCard(key, newer.requestSequence!), isNull);
          await tap('acp.deny', target: remaining);
          expect(agent.responses, isEmpty);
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
        expect(agent.responses, isEmpty);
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

      for (final posting in [false, true]) {
        for (final same in [true, false]) {
          test('window close route same=$same posting=$posting', () async {
            if (posting) prefsGate = Completer<void>();
            await question();
            expect(shown.isEmpty, posting);
            windows.add(
              MonkeyMuxSessionWindowState(
                hostId: key.hostId,
                sessionName: 'work',
                connectionId: 99,
                route: route(same ? 22 : 2222),
                closedWindowIds: const {'@7'},
              ),
            );
            await pumpAcpEventLoop();
            prefsGate?.complete();
            await pumpAcpEventLoop();
            if (same && posting) {
              expect(shown, isEmpty);
              return;
            }
            expect(shown, hasLength(1));
            expect(lifecycle.routeForRequest(latest().requestRef!), route(22));
            expect(latest().encode().contains('demo.example'), isFalse);
            expect(service.isAcpRequestResolved(latest()), same);
            await tap('acp.reply', input: 'blue');
            expect(agent.replyCount, same ? 0 : 1);
          });
        }
      }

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
        expect(updates.first.method, android ? 'remove' : 'cancel');
        expect(opened.single, latest());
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

      List<AcpQuestionResponseEntry> answers(AcpSessionKey session) => manager
          .state
          .byKeyValue(session.value)!
          .timeline
          .entries
          .whereType<AcpQuestionResponseEntry>()
          .toList();

      Future<void> reconnect() async {
        for (final status in [
          MonkeyMuxAcpTransportStatus.reconnecting,
          MonkeyMuxAcpTransportStatus.connected,
        ]) {
          final live = status == MonkeyMuxAcpTransportStatus.connected;
          connector.isTransportConnectedByBridge[key.bridgeId] = live;
          agent.responseGeneration = live ? 2 : null;
          connector.stateControllers.first.add(
            MonkeyMuxAcpTransportState(
              status: status,
              bridgeId: key.bridgeId,
              lastDeliveredSequence: agent.sequence,
            ),
          );
          await pumpAcpEventLoop();
        }
      }

      for (final (kind, message) in [
        ('restart', 'Should I restart the service?'),
        ('restart choice', 'Which service should I restart?'),
        ('merge destination', 'Which branch should I merge into main?'),
        ('commit', 'Which commit should we revert?'),
        ('environments', 'Which environments should I update?'),
        ('databases', 'Which databases should I migrate?'),
        (
          'Spanish deployment',
          '¿En qué entorno debería desplegar la aplicación?',
        ),
        ('German deployment', 'Welche Version soll ich bereitstellen?'),
        ('Japanese deployment', 'どの環境にデプロイしますか？'),
        ('Chinese deployment', '该部署到哪个环境？'),
        (
          'unidentified consequence',
          'Which route would work best for everyone?',
        ),
        ('unknown operation', 'Which shard should I rebalance?'),
        ('unseen subject', 'Would you prefer the other approach?'),
        ('only a label', 'Destination?'),
        ('multiple instructions', 'Pick a title. Then publish the post.'),
        ('unseen target', 'Use the previous selection?'),
        ('ambiguous approval', 'Is this acceptable?'),
        ('format confirmation', 'Should I format the disk?'),
        ('format target', 'Which volume should I format?'),
        ('format target without a modal', 'Pick a partition for reformatting'),
        ('storage with an ordinary verb', 'Which disk should I use?'),
        ('storage follow-up', 'Which volumes need attention?'),
        ('binary proposal', 'Should I invite the new collaborator?'),
        ('delegated side effect', 'Which collaborator should I invite?'),
        ('delegated target', 'Where should we put the invoice?'),
        ('delegated action', 'May I handle the remaining tasks?'),
        ('implicit permission', 'Can I edit the files?'),
        ('save decision', 'Should I save the changes?'),
        (
          'secondary style reference',
          'Which endpoint should I use for the color theme?',
        ),
        (
          'style with additional instruction',
          'Which color should I use to reroute traffic?',
        ),
        (
          'translated operation with style',
          'Welche Farbe soll ich bereitstellen?',
        ),
        ('stop', 'Should I stop the server?'),
        ('reboot', 'May I reboot the server?'),
        ('rollback', 'Roll back the upgrade now'),
        ('shutdown', 'Ready to shut down the cluster'),
        ('restart in Spanish', '¿Reinicio el servicio ahora?'),
        ('stop in French', 'Arrêter le serveur maintenant'),
        ('restart in Japanese', 'サービスを再起動しますか'),
      ]) {
        test('operational confirmation requires review, $kind', () async {
          await question(message: message);
          expect(
            shown.single[android ? 'question' : 'body'] == message,
            isTrue,
          );
          expectButtons(AcpNotificationButtons.review);
          await tap('acp.reply', input: 'yes');
          expect(agent.replyCount, 0);
          expect(answers(key), isEmpty);
        });
      }

      test('an inline receipt records once after a successful write', () async {
        agent.inlineReceipt = true;
        await question();
        await tap('acp.reply', input: 'blue');
        expect(agent.replyCount, 1);
        expect(answers(key), hasLength(1));
      });

      group('history handoff', () {
        late _PausedHistory worker;
        late AcpSessionKey other;
        setUp(() async {
          other = key;
          allowSecondChat = true;
          worker = _PausedHistory();
          history = worker;
          agent = _Agent(
            onRequest: (transport, id, method, params) {
              if (!worker.direct || method != 'session/load') return false;
              for (final text
                  in worker.surrounding ? ['A', 'B'] : ['Earlier']) {
                transport.notify('session/update', {
                  'sessionId': params['sessionId'],
                  'update': {
                    'sessionUpdate': 'agent_message_chunk',
                    if (worker.surrounding) 'messageId': text,
                    'content': {'type': 'text', 'text': text},
                  },
                });
              }
              worker.started.complete();
              worker._completion = worker.resume.future.then(
                (_) => transport.reply(id, const {}),
              );
              return true;
            },
          )..holdReceipt = true;
          addTearDown(() {
            if (!worker.resume.isCompleted) worker.resume.complete();
          });
          connector.availableBridges.add('worker-test');
          connector.beginHistoryLoad = ({
            required sessionId,
            required loadRequestId,
            required maxFrameBytes,
            required childParents,
            required toolCallDefaults,
            required onTimeline,
            required onChildSession,
          }) => worker.direct ? null : (worker..deliver = onTimeline);
          final joined = await manager.reconnectSession(
            hostId: 7,
            providerId: AcpBuiltinProviderIds.codex,
            bridgeId: 'worker-test',
            acpSessionId: 'running-chat',
            cwd: '/private',
            knownRemoteBridge: fakeAcpBridgeMetadata(
              'worker-test',
              inFlightTurnCount: 1,
            ),
          ) as AcpSessionLaunchStarted;
          key = joined.key;
          connector.isTransportConnectedByBridge[key.bridgeId] = true;
          await pumpAcpEventLoop();
        });

        Future<void> replyInApp() async {
          final request = manager.state
              .byKeyValue(key.value)!
              .pendingElicitations
              .single;
          await manager.acceptElicitation(
            key,
            request.requestKey,
            content: {'note': 'blue'},
          );
          await pumpAcpEventLoop();
        }

        for (final direct in [true, false]) {
          for (final timing in ['in app', 'before', 'after']) {
            test(
              'anchors $timing reply between replayed messages, direct = $direct',
              () async {
                worker
                  ..direct = direct
                  ..surrounding = true;
                void output(String id) => agent.notify('session/update', {
                  'sessionId': key.acpSessionId,
                  'update': {
                    'sessionUpdate': 'agent_message_chunk',
                    'messageId': id,
                    'content': {'type': 'text', 'text': id},
                  },
                });
                output('A');
                await question();
                final sent = now;
                if (timing == 'in app') {
                  await replyInApp();
                } else {
                  await tap('acp.reply', input: 'blue');
                  if (timing == 'before') agent.receipt!();
                }
                output('B');
                await pumpAcpEventLoop();
                now = now.add(const Duration(seconds: 7));
                await worker.start();
                await worker.handOver();
                if (timing == 'after') agent.receipt!();
                await pumpAcpEventLoop();
                final entries = manager.state
                    .byKeyValue(key.value)!
                    .timeline
                    .entries;
                expect(
                  entries.map(
                    (e) => e is AcpMessageEntry ? e.messageId : 'reply',
                  ),
                  ['A', 'reply', 'B'],
                );
                expect(answers(key).single.sentAt, sent);
                expect(agent.replyCount, 1);
              },
            );
          }
        }

        for (final path in ['in app', 'confirmed before', 'confirmed after']) {
          test(
            'direct reload preserves earlier provider output for $path',
            () async {
              worker.direct = true;
              agent.notify('session/update', {
                'sessionId': key.acpSessionId,
                'update': {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'Earlier'},
                },
              });
              await pumpAcpEventLoop();
              await question();
              if (path == 'in app') {
                await replyInApp();
              } else {
                await tap('acp.reply', input: 'blue');
                if (path == 'confirmed before') agent.receipt!();
              }
              await worker.start();
              await worker.handOver();
              if (path == 'confirmed after') agent.receipt!();
              await pumpAcpEventLoop();
              final entries = manager.state
                  .byKeyValue(key.value)!
                  .timeline
                  .entries;
              expect(entries, [
                isA<AcpMessageEntry>(),
                isA<AcpQuestionResponseEntry>(),
              ]);
              expect(agent.replyCount, 1);
            },
          );
        }

        for (final timing in [
          'before',
          'during',
          'after',
          'send during',
          'unconfirmed',
          'stale',
        ]) {
          test('notification receipt $timing', () async {
            await question();
            if (timing == 'send during') await worker.start();
            final sent = now;
            await tap('acp.reply', input: 'blue');
            final receipt = agent.receipt!;
            now = now.add(const Duration(seconds: 5));
            if (timing == 'before') receipt();
            if (timing != 'send during') await worker.start();
            if (timing == 'during' || timing == 'send during') receipt();
            await worker.handOver();
            if (timing == 'stale') agent.responseGeneration = 2;
            if (timing != 'unconfirmed') {
              receipt();
              receipt();
            }
            await pumpAcpEventLoop();
            final entries = manager.state
                .byKeyValue(key.value)!
                .timeline
                .entries;
            expect(entries.whereType<AcpMessageEntry>(), hasLength(1));
            if (timing == 'unconfirmed' || timing == 'stale') {
              expect(answers(key), isEmpty);
            } else {
              expect(answers(key).single.sentAt, sent);
              expect(
                answers(key).single.answers.single.answer == 'blue',
                isTrue,
              );
            }
            expect(answers(other), isEmpty);
            expect(agent.replyCount, 1);
          });
        }

        for (final timing in ['before', 'during', 'after']) {
          test('in-app answer $timing load', () async {
            if (timing != 'after') await question();
            final sent = now;
            if (timing == 'before') await replyInApp();
            await worker.start();
            if (timing == 'during') await replyInApp();
            await worker.handOver();
            if (timing == 'after') {
              await question();
              await replyInApp();
            }
            expect(answers(key).single.sentAt, sent);
            expect(answers(other), isEmpty);
            expect(agent.replyCount, 1);
          });
        }

        for (final reverse in [false, true]) {
          test(
            'preserves send order through reversed receipts = $reverse',
            () async {
              await question(id: 1);
              await tap('acp.reply', input: 'blue');
              final first = agent.receipt!;
              await question(id: 2);
              await tap('acp.reply', input: 'green');
              final second = agent.receipt!;
              (reverse ? second : first)();
              await worker.start();
              await worker.handOver();
              first();
              second();
              first();
              await pumpAcpEventLoop();
              expect(answers(key).map((e) => e.answers.single.answer), [
                'blue',
                'green',
              ]);
              expect(agent.replyCount, 2);
            },
          );
        }

        for (final early in [false, true]) {
          test(
            'keeps late output around a reply confirmed before handoff = $early',
            () async {
              await question();
              await worker.start();
              void output(String text) => agent.notify('session/update', {
                'sessionId': key.acpSessionId,
                'update': {
                  'sessionUpdate': 'agent_message_chunk',
                  'messageId': 'live',
                  'content': {'type': 'text', 'text': text},
                },
              });
              output('Before');
              await pumpAcpEventLoop();
              await tap('acp.reply', input: 'blue');
              final receipt = agent.receipt!;
              if (early) receipt();
              output('After');
              await pumpAcpEventLoop();
              await worker.handOver();
              if (!early) receipt();
              await pumpAcpEventLoop();
              final entries = manager.state
                  .byKeyValue(key.value)!
                  .timeline
                  .entries;
              expect(
                entries.map((entry) => entry is AcpQuestionResponseEntry),
                [false, false, true, false],
              );
              expect(agent.replyCount, 1);
            },
          );
        }

        test('a detached owner cannot accept a delayed receipt', () async {
          await question();
          await tap('acp.reply', input: 'blue');
          final receipt = agent.receipt!;
          await worker.start();
          await worker.handOver();
          await manager.detachSession(key);
          receipt();
          await pumpAcpEventLoop();
          expect(answers(key), isEmpty);
          expect(answers(other), isEmpty);
          expect(agent.replyCount, 1);
        });

        test(
          'a discarded load keeps a prior in-app answer exactly once',
          () async {
            worker.empty = true;
            await question();
            await replyInApp();
            await worker.start();
            await worker.handOver();
            expect(answers(key), hasLength(1));
            expect(agent.replyCount, 1);
          },
        );
      });

      test('a confirmed reply has in-app parity once in its own history across reconnect', () async {
        final (_, other) = await startSecondChat(
          AcpBuiltinProviderIds.openCode,
        );
        agent.notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Earlier history'},
          },
        });
        await question(id: 'in-app');
        final pending = manager.state
            .byKeyValue(key.value)!
            .pendingElicitations
            .single;
        await manager.acceptElicitation(
          key,
          pending.requestKey,
          content: {'note': '  blue  '},
        );
        await pumpAcpEventLoop();
        final inApp = answers(key).single;
        agent.holdReceipt = true;
        await question();
        final notification = latest();
        expectButtons(AcpNotificationButtons.input);
        await tap('acp.reply', target: notification, input: '  blue  ');
        expect(answers(key), hasLength(1));
        agent.receipt!();
        await pumpAcpEventLoop();
        await tap('acp.reply', target: notification, input: 'different');
        await reconnect();
        final entries = answers(key);
        expect(entries, hasLength(2));
        expect(entries.last.answers.single == inApp.answers.single, isTrue);
        expect(entries.last.answers.single.answer == 'blue', isTrue);
        expect(
          entries.last.answers.single.question == 'Which color should I use?',
          isTrue,
        );
        expect(
          manager.state.byKeyValue(key.value)!.timeline.entries.first,
          isA<AcpMessageEntry>(),
        );
        expect(answers(other), isEmpty);
        expect(agent.replyCount, 2);
        expect(agent.methods, isNot(contains('session/prompt')));
      });

      test(
        'a delayed receipt places the reply at send time before later output',
        () async {
          void output(String text) => agent.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'same-message',
              'content': {'type': 'text', 'text': text},
            },
          });
          output('Before');
          await question();
          agent.holdReceipt = true;
          final sent = now;
          await tap('acp.reply', input: 'blue');
          now = now.add(const Duration(seconds: 7));
          output('After');
          await pumpAcpEventLoop();
          expect(answers(key), isEmpty);
          agent.receipt!();
          await pumpAcpEventLoop();
          final chat = manager.state.byKeyValue(key.value)!;
          final entries = chat.timeline.entries;
          expect(entries, hasLength(3));
          expect((entries[1] as AcpQuestionResponseEntry).sentAt, sent);
          expect(
            entries.whereType<AcpMessageEntry>().map(
              (m) => (m.content.single as AcpTextContent).text,
            ),
            ['Before', 'After'],
          );
          expect(
            entries.map((entry) => entry.order),
            orderedEquals(entries.map((entry) => entry.order).toList()..sort()),
          );
          expect(agent.replyCount, 1);
        },
      );

      for (final failure in ['refusal', 'lost receipt', 'unconfirmed']) {
        test('no response history after $failure', () async {
          agent
            ..refuseWrite = failure == 'refusal'
            ..holdReceipt = true;
          await question();
          await tap('acp.reply', input: 'blue');
          if (failure == 'lost receipt') {
            await reconnect();
            agent.receipt!();
          }
          await pumpAcpEventLoop();
          expect(answers(key), isEmpty);
          expect(agent.replyCount, failure == 'refusal' ? 0 : 1);
        });
      }

      final samples =
          (jsonDecode(
                File('docs/push-notification-vectors.json').readAsStringSync(),
              ) as Map)['questionCases']
              as Map;
      for (final name in samples.keys.cast<String>()) {
        for (final enabled in [false, true]) {
          test(
            '$name shows only the question with previews = $enabled',
            () async {
              final fixture = samples[name] as Map;
              final expected = fixture['question']! as String;
              final raw = fixture['form']! as Map<String, Object?>;
              if (name == 'claude' || name == 'codex') {
                (agent, key) = await startSecondChat(
                  name == 'claude'
                      ? AcpBuiltinProviderIds.claudeAgent
                      : AcpBuiltinProviderIds.codex,
                );
              }
              final params = switch (name) {
                'claude' => claudeStoreQuestion,
                'codex' => codexMigrationQuestion,
                _ => raw,
              };
              expect(
                const DeepCollectionEquality().equals(raw, params),
                isTrue,
              );
              options = enabled
                  ? const AgentAlertOptions(
                      epoch: 'test-epoch',
                      quickReply: true,
                    )
                  : const AgentAlertOptions();
              agent.request('choices', 'elicitation/create', {
                ...params,
                'sessionId': key.acpSessionId,
              });
              await pumpAcpEventLoop();
              expect(
                manager.state.byKeyValue(key.value)!.pendingElicitations,
                hasLength(1),
              );
              final display = android ? 'question' : 'body';
              final posted = Map<Object?, Object?>.of(shown.single);
              final text = posted.remove(display);
              expect(text == expected, enabled);
              if (!enabled) {
                expect(
                  text == null || text == 'Open the app to review and respond.',
                  isTrue,
                );
              }
              final encoded = jsonEncode(posted);
              for (final hidden in [
                expected,
                'Codex needs your input to continue.',
                'Sessions',
                'Redis',
                'migration',
                'Migration',
                'Online',
                'user_note',
                'question_0',
                'requestedSchema',
                'Additional answer or note',
                'staging or prod',
                'Environment',
                'Mapping',
                'Alpine',
                'Step 1',
                'PostgreSQL (recommended)',
                'Node.js 22',
                'staging, prod',
                'GitHub',
                'DockerCompose',
              ]) {
                expect(encoded.contains(hidden), isFalse);
              }
              final direct = enabled && fixture['reply'] == true;
              expectButtons(
                direct
                    ? AcpNotificationButtons.input
                    : AcpNotificationButtons.review,
              );
              await tap('acp.reply', input: 'blue');
              expect(agent.replyCount, direct ? 1 : 0);
              if (!direct) expect(answers(key), isEmpty);
            },
          );
        }
      }

      test('localized plain questions keep their text and require clear intent for Reply', () async {
        final vectors = jsonDecode(
          File('docs/push-notification-vectors.json').readAsStringSync(),
        ) as Map;
        for (final sample
            in (vectors['plainQuestionCases'] as List).cast<Map>()) {
          final text = sample['text']! as String;
          final id = shown.length;
          await question(id: id, message: text);
          expect(shown.last[android ? 'question' : 'body'] == text, isTrue);
          final direct = sample['reply'] == true;
          expectButtons(
            direct
                ? AcpNotificationButtons.input
                : AcpNotificationButtons.review,
          );
          final before = agent.replyCount;
          await tap('acp.reply', input: 'blue');
          expect(agent.replyCount, before + (direct ? 1 : 0));
          agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': id});
          await pumpAcpEventLoop();
        }
      });

      test(
        'a custom key returns only the validated answer to that field',
        () async {
          await question(
            message: 'Pick a caption for the home page',
            fields: const {'heroCaption-2': _text},
          );
          expectButtons(AcpNotificationButtons.input);
          expect(jsonEncode(shown.last).contains('heroCaption-2'), isFalse);
          await tap('acp.reply', input: 'Welcome');
          expect(
            const DeepCollectionEquality().equals(
              agent.responses['question']!['result'],
              {
                'action': 'accept',
                'content': {'heroCaption-2': 'Welcome'},
              },
            ),
            isTrue,
          );
          expect(agent.replyCount, 1);
        },
      );

      test('unsafe schema metadata and invalid multi-select fields veto a safe prompt', () async {
        const options = {
          'type': 'string',
          'enum': ['First', 'Second'],
        };
        for (final (schema, field) in [
          ({'description': 'Enter your pass phrase'}, _text),
          ({'title': 'Verification code'}, _text),
          (
            const <String, Object?>{},
            {'type': 'string', 'description': 'Use your API key'},
          ),
          (
            const <String, Object?>{},
            {
              'type': 'string',
              'oneOf': [
                {
                  'const': 'a',
                  'title': 'First',
                  'description': 'Login credentials',
                },
                {'const': 'b', 'title': 'Second'},
              ],
            },
          ),
          (
            const <String, Object?>{},
            {'type': 'array', 'items': options, 'maxItems': 0},
          ),
          (
            const <String, Object?>{},
            {'type': 'array', 'items': options, 'minItems': 3},
          ),
          (
            const <String, Object?>{},
            {
              'type': 'array',
              'items': {...options, 'format': 'password'},
            },
          ),
          (
            const <String, Object?>{},
            {
              'type': 'array',
              'items': options,
              'default': ['First'],
            },
          ),
        ]) {
          final id = shown.length;
          await question(id: id, fields: {'custom': field}, schema: schema);
          expectButtons(AcpNotificationButtons.review);
          expect(jsonEncode(shown.last).contains('Which color'), isFalse);
          await tap('acp.reply', input: 'blue');
          expect(agent.replyCount, 0);
          agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': id});
          await pumpAcpEventLoop();
        }
      });

      test('benign punctuation and PIN substrings in metadata stay out of a preview-only choice', () async {
        const labels = [
          'Mapping',
          'Alpine',
          'Keyboard',
          'KeyboardLayout',
          'Hotkey',
          'editorHotkey',
          'Wildcard',
          'Node.js 22',
          'PostgreSQL (recommended)',
        ];
        await question(
          message: 'Which store?',
          fields: {
            'question_0': {
              'type': 'string',
              'title': 'Step 1',
              'oneOf': [
                for (final label in labels) {'const': label, 'title': label},
              ],
            },
            'question_0_custom': {'type': 'string', 'title': 'Other'},
          },
          schema: const {'required': <String>[]},
        );
        expect(
          shown.single[android ? 'question' : 'body'] == 'Which store?',
          isTrue,
        );
        expectButtons(AcpNotificationButtons.review);
        final posted = jsonEncode(shown.single);
        expect([...labels, 'Step 1'].any(posted.contains), isFalse);
        await tap('acp.reply', input: 'Mapping');
        expect(agent.responses, isEmpty);
      });

      test(
        'operational field names veto an otherwise eligible preference',
        () async {
          for (final name in [
            'mergeTarget',
            'targetDatabases',
            'restart_service',
            'prodEnv',
            'diskTarget',
            'targetVolumes',
            'partitionToFormat',
            'runScript',
          ]) {
            final id = shown.length;
            await question(id: id, fields: {name: _text});
            expectButtons(AcpNotificationButtons.review);
            expect(jsonEncode(shown.last).contains(name), isFalse);
            await tap('acp.reply', input: 'blue');
            expect(agent.replyCount, 0);
            agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': id});
            await pumpAcpEventLoop();
          }
        },
      );

      test(
        'credentials and cards in form metadata keep alerts private',
        () async {
          for (final field in [
            {'pin': _text},
            {'device_pin': _text},
            {'access_keys': _text},
            {'device2FA': _text},
            {'user2FA': _text},
            {'device2FAValue': _text},
            {'cardCvv': _text},
            {'sshKey': _text},
            {'encryptionKey': _text},
            {'encryptionKeys': _text},
            {'clientSSHKey': _text},
            {'deviceOTPValue': _text},
            {
              'answer': {..._text, 'title': 'backupKeys'},
            },
            {
              'answer': {..._text, 'description': 'savedCardDetails'},
            },
            {
              'answer': {
                'type': 'string',
                'enum': ['userPINCode', 'Other'],
              },
            },
            {'cardnumber': _text},
            {'cardNumber': _text},
            {'licenseKeys': _text},
            {
              'answer': {..._text, 'title': 'Gift cards'},
            },
            {
              'answer': {..._text, 'title': 'License keys'},
            },
            {
              'answer': {..._text, 'description': 'Signing keys'},
            },
            {
              'answer': {
                'type': 'string',
                'enum': ['Gift cards', 'Other'],
              },
            },
            {'senha': _text},
            {
              'answer': {
                'type': 'string',
                'enum': ['Permitir', 'Rechazar'],
              },
            },
            {
              'answer': {
                'type': 'string',
                'enum': ['Ausführen', 'Löschen'],
              },
            },
            {
              'answer': {..._text, 'title': 'PIN code'},
            },
            {
              'answer': {
                'type': 'string',
                'enum': ['PIN', 'Other'],
              },
            },
          ]) {
            final id = shown.length;
            await question(id: id, fields: field);
            expectButtons(AcpNotificationButtons.review);
            expect(jsonEncode(shown.last).contains('Which color'), isFalse);
            await tap('acp.reply', input: 'blue');
            expect(agent.replyCount, 0);
            agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': id});
            await pumpAcpEventLoop();
          }
        },
      );

      test(
        'a single enumerated choice can preview but never send free text',
        () async {
          await question(
            fields: const {
              'answer': {
                'type': 'string',
                'enum': ['Blue', 'Green'],
              },
            },
          );
          expectButtons(AcpNotificationButtons.review);
          expect(
            shown.single[android ? 'question' : 'body'] ==
                'Which color should I use?',
            isTrue,
          );
          await tap('acp.reply', input: 'Blue');
          expect(agent.replyCount, 0);
        },
      );

      test('ambiguous and sensitive schema changes stay private', () async {
        for (final alter in [
          'link',
          'role',
          'companion',
          'description',
          'default',
          'private',
          'extra',
          'multi',
          'conflict',
          'option',
        ]) {
          final params = jsonDecode(
            jsonEncode(codexMigrationQuestion),
          ) as Map<String, dynamic>;
          final schema = params['requestedSchema'] as Map;
          final fields = schema['properties'] as Map;
          final field = fields['migration'] as Map;
          final note = fields['migration_note'] as Map;
          final meta = (note['_meta'] as Map)['codex'] as Map;
          switch (alter) {
            case 'link':
              meta['questionId'] = 'second';
            case 'role':
              meta['role'] = 'other';
            case 'companion':
              note['format'] = 'password';
            case 'description':
              field['description'] = field.remove('title');
            case 'default':
              field['default'] = 'Online';
            case 'private':
              field['title'] = 'What is your password?';
            case 'extra':
              params['_meta'] = {'tool': 'secret'};
            case 'multi':
              fields['next'] = {'type': 'string'};
            case 'conflict':
              params['message'] = 'Which store?';
            case 'option':
              ((field['oneOf'] as List).first as Map)['title'] = 'Allow once';
          }
          agent.request(alter, 'elicitation/create', {
            ...params,
            'sessionId': key.acpSessionId,
          });
          await pumpAcpEventLoop();
          expectButtons(AcpNotificationButtons.review);
          expect(shown.last['question'], isNull);
          expect(
            shown.last['body'] == 'Open the app to review and respond.',
            isTrue,
          );
          await tap('acp.reply', input: 'Online');
          expect(agent.responses, isEmpty);
          agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': alter});
          await pumpAcpEventLoop();
        }
      });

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
        await question();
        final old = latest();
        unlockCheck = Completer<bool>();
        final tapFuture = tap('acp.reply', input: 'yes');
        await pumpAcpEventLoop();
        agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': 'question'});
        await pumpAcpEventLoop();
        await question();
        expect(latest().requestRef, isNot(old.requestRef));
        unlockCheck!.complete(true);
        await tapFuture;
        await tap('acp.reply', target: old, input: 'yes');
        expect(agent.responses, isEmpty);
      });

      test('an expired request stays available only in the app', () async {
        await question();
        final sent = await time.withClock(
          time.Clock.fixed(DateTime.now().add(const Duration(minutes: 11))),
          () => service.onAcpAction!(
            latest(),
            AcpNotificationAction.reply,
            'yes',
          ),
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
          await question(id: '1');
          await Future.wait([
            service.onAcpAction!(latest(), AcpNotificationAction.reply, 'yes'),
            service.onAcpAction!(latest(), AcpNotificationAction.reply, 'no'),
          ]);
          expect(agent.replyCount, 1);
          expect(agent.responses.keys, ['1']);
          await pumpAcpEventLoop();
          expect(answers(key), hasLength(1));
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

      test('new fork or request cannot inherit a review sequence', () async {
        await question();
        final target = latest();
        final sequence = target.requestSequence!;
        expect(manager.reviewCard(key, sequence), contains('elicitation:'));
        expect(
          manager.reviewCard(
            AcpSessionKey.of(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: 'different',
            ),
            sequence,
          ),
          isNull,
        );
        agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': 'question'});
        await pumpAcpEventLoop();
        await question();
        expect(manager.reviewCard(key, sequence), isNull);
        expect(manager.reviewCard(key, latest().requestSequence!), isNotNull);
        expect(agent.responses, isEmpty);
      });

      test('review after opt-out removes visible previews and reply', () async {
        await question();
        options = const AgentAlertOptions();
        revision++;
        lifecycle.privacyChanged();
        await pumpAcpEventLoop();
        if (android) {
          expect(updates.last.method, 'review');
          expect(
            (updates.last.arguments as Map).containsKey('question'),
            isFalse,
          );
        } else {
          expectButtons(AcpNotificationButtons.review);
          expect(shown.last['body'] == 'Which color should I use?', isFalse);
        }
        await tap('acp.reply', input: 'yes');
        expect(agent.responses, isEmpty);
      });

      test(
        'missing privacy preference does not fall back to display defaults',
        () async {
          prefsFail = true;
          await question();
          expectButtons(AcpNotificationButtons.review);
          expect(jsonEncode(shown).contains('Which color'), isFalse);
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

        for (final native in [true, false]) {
          test(
            'Android tag survives restart and only its exact alert clears, native = $native',
            () async {
              nativeActions = native;
              await question();
              final original = latest();
              final slot = acpNotificationIdFor(original);
              Map<String, Object?> tagOnly(AcpNotificationPayload p) => {
                'id': slot,
                'tag': p.requestRef,
                'channelId': acpNotificationChannelId,
              };
              visible = [tagOnly(original)];
              final restarted = LocalNotificationService();
              addTearDown(restarted.dispose);
              final first = await restarted.deliveredNotifications();
              expect(first.single.payload, original.encode());
              final active = await activeNotificationsWithRoutes(
                FlutterLocalNotificationsPlugin(),
              );
              final matched = await matchingActiveNotificationsForClear(
                active,
                PushNotificationClearRequest(
                  hostRef: 'fake',
                  hostId: key.hostId,
                  sessionName: 'work',
                  windowId: '@7',
                  bridgeId: key.bridgeId,
                  timestamp: DateTime.now(),
                  seed: Uint8List(32),
                ),
              );
              expect(matched.single.tag, original.requestRef);
              final stored = await const FlutterSecureStorage().readAll();
              expect(
                stored.values.any((value) => value.contains('Which color')),
                isFalse,
              );
              await question(id: 'replacement');
              final replacement = latest();
              expect(replacement.requestRef, isNot(original.requestRef));
              expect(
                updates.where((c) => c.method == 'cancel').last.arguments,
                containsPair('tag', original.requestRef),
              );
              visible = [tagOnly(replacement)];
              expect(
                await restarted.removeDeliveredNotifications(first),
                isEmpty,
              );
              final current = await activeNotificationsWithRoutes(
                FlutterLocalNotificationsPlugin(),
              );
              expect(
                confirmedActiveNotificationsForClear(matched, current),
                isEmpty,
              );
              final second = await restarted.deliveredNotifications();
              expect(second.single.payload, replacement.encode());
              expect(
                await restarted.removeDeliveredNotifications(second),
                hasLength(1),
              );
              expect(
                updates.last.arguments,
                containsPair('tag', replacement.requestRef),
              );
            },
          );
        }

        test(
          'legacy plugin removes only the original delivered request',
          () async {
            nativeActions = false;
            await permission();
            final target = latest();
            agent.notify(kAcpPeerRequestResolvedMethod, {
              'requestId': 'private-wire-id',
            });
            await pumpAcpEventLoop();
            expect(updates.map((call) => call.method), contains('cancel'));
            expect(service.isAcpRequestResolved(target), isTrue);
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
