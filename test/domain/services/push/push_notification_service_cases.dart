import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/agent_notification_privacy.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_crypto.dart';
import 'package:monkeyssh/domain/services/push/push_device_store.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_context.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:notification_privacy/notification_privacy.dart';

import '../../../helpers/recording_diagnostics_logger.dart';

const _fid = 'cTestFidThatMustNeverBeLogged';
const _ticket = 'v1.k1.sealed-ticket-that-must-never-be-logged';
const _deviceId = 'pX7cQe2LrV0sNw4yJk9aTg';

class _FakeGateway implements PushMessagingGateway {
  bool permission = true;
  String? fid = _fid;
  Exception? registerError;
  Exception? unregisterError;
  Exception? deleteError;
  Completer<void>? registrationGate;
  Exception? autoInitError;
  Exception? autoInitOffError;
  final calls = <String>[];
  final registrations = <Map<String, Object?>>[];
  final appNotificationFlags = <bool>[];
  final registered = StreamController<String>.broadcast();
  final messages = StreamController<PushRemoteMessage>.broadcast();
  final opened = StreamController<PushRemoteMessage>.broadcast();
  int ticketGeneration = 0;

  Future<void> close() async {
    await registered.close();
    await messages.close();
    await opened.close();
  }

  @override
  Future<bool> requestPermission() async {
    calls.add('requestPermission');
    return permission;
  }

  @override
  Future<void> setAutoInitEnabled({required bool enabled}) async {
    calls.add('autoInit:$enabled');
    if (autoInitError case final Exception error) throw error;
    if (!enabled) {
      if (autoInitOffError case final Exception error) throw error;
    }
  }

  @override
  Future<String?> registerInstallation() async {
    calls.add('registerInstallation');
    await registrationGate?.future;
    return fid;
  }

  @override
  Future<void> unregisterInstallation() async {
    calls.add('unregisterInstallation');
    if (unregisterError case final Exception error) throw error;
  }

  @override
  Future<void> deleteInstallation() async {
    calls.add('deleteInstallation');
    if (deleteError case final Exception error) throw error;
  }

  @override
  Stream<String> get onRegistered => registered.stream;

  @override
  Stream<PushRemoteMessage> get onMessage => messages.stream;

  @override
  Stream<PushRemoteMessage> get onMessageOpenedApp => opened.stream;

  @override
  Future<PushRemoteMessage?> getInitialMessage() async => null;

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
  }) async {
    calls.add('register');
    appNotificationFlags.add(appNotifications);
    registrations.add({'fid': fid, 'platform': platform, 'deviceId': deviceId});
    if (registerError case final Exception error) throw error;
    ticketGeneration++;
    return PushRegistration(
      deviceId: deviceId ?? _deviceId,
      ticket: ticketGeneration == 1 ? _ticket : '$_ticket-$ticketGeneration',
    );
  }
}

class _MemorySecretStore implements PushSecretStore {
  final values = <String, String>{};

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

class _GatedRegisterGateway extends _FakeGateway {
  _GatedRegisterGateway(this.gate);

  final Completer<void> gate;

  @override
  Future<PushRegistration> register({
    required String fid,
    required String platform,
    String? deviceId,
    bool appNotifications = false,
  }) async {
    calls.add('register');
    await gate.future;
    return super
        .register(
          fid: fid,
          platform: platform,
          deviceId: deviceId,
          appNotifications: appNotifications,
        )
        .then((registration) {
          calls.removeLast();
          return registration;
        });
  }
}

class _ThrowingSecretStore implements PushSecretStore {
  @override
  Future<void> delete(String key) async {}

  @override
  Future<String?> read(String key) async =>
      throw Exception('keychain unavailable');

  @override
  Future<void> write(String key, String value) async {}
}

class _FakeLink implements PushHostLink {
  _FakeLink({
    required this.connectionId,
    required this.hostId,
    this.activeWindowId,
    this.endpoint = const (
      jumpHostId: null,
      hostname: 'one.example',
      port: 22,
      username: 'demo',
    ),
    this.sessionName = 'main',
  });

  @override
  bool supportsQuestions = true;

  @override
  final NotificationEndpoint endpoint;

  @override
  final int connectionId;

  @override
  final int hostId;

  @override
  final String sessionName;

  @override
  String? activeWindowId;

  @override
  String get clientId => 'client-$connectionId';

  final commands = <Map<String, Object?>>[];
  List<bool>? presenceReports;
  bool unsupported = false;
  String testResult = 'sent';
  void Function()? onTest;

  /// Answers to the next push_test commands, before [testResult].
  final testResults = <String>[];
  String? registerResult;
  Completer<void>? registerGate;

  /// Whether the helper applies registration events (0.1.233+) and echoes
  /// them on push_registered.
  bool filtersEvents = true;

  /// Whether push_unregister fails, as when the connection drops mid-way.
  bool failUnregister = false;

  Iterable<String> get types =>
      commands.map((command) => command['type']! as String);

  @override
  Future<MonkeyMuxPushControlResult> send(
    Map<String, Object?> command, {
    bool lowPriority = false,
  }) async {
    commands.add(command);
    if (command['type'] == 'push_presence') {
      presenceReports?.add((command['push']! as Map)['foreground'] as bool);
    }
    if (unsupported) {
      // As runPushControl: an unregister an older helper refused only fails.
      return MonkeyMuxPushControlResult(
        ok: false,
        unsupported: command['type'] != 'push_unregister',
      );
    }
    if (command['type'] == 'push_unregister' && failUnregister) {
      return const MonkeyMuxPushControlResult(ok: false);
    }
    if (command['type'] == 'push_register') {
      await registerGate?.future;
      final result = registerResult;
      if (result != null) {
        registerResult = null;
        return MonkeyMuxPushControlResult(ok: true, result: result);
      }
      final push = command['push']! as Map<String, Object?>;
      return MonkeyMuxPushControlResult(
        ok: true,
        result: 'registered',
        events: filtersEvents ? (push['events']! as List<String>) : null,
      );
    }
    if (command['type'] == 'push_test') onTest?.call();
    return MonkeyMuxPushControlResult(
      ok: true,
      result: command['type'] == 'push_test'
          ? (testResults.isEmpty ? testResult : testResults.removeAt(0))
          : null,
    );
  }
}

class _MemoryContextStore implements PushNotificationContextStore {
  String? stored;
  int writes = 0;
  Future<void> Function()? beforeWrite;

  @override
  Future<void> write(String encoded) async {
    if (beforeWrite case final pause?) await pause();
    stored = encoded;
    writes++;
  }

  @override
  Future<String?> read() async => stored;

  @override
  Future<void> delete() async => stored = null;
}

class _UnlockedDevice extends AuthService {
  @override
  Future<bool> isAuthEnabled() async => false;
}

class _Harness {
  _Harness({_FakeGateway? gateway}) : gateway = gateway ?? _FakeGateway() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    settings = SettingsService(database);
  }

  AgentAlertOptions options = const AgentAlertOptions();
  bool nativeConsent = false;
  bool useHostDatabase = false;
  String? readFailure;
  void Function()? onChoiceRead;
  late final AppDatabase database;
  late final SettingsService settings;
  final _FakeGateway gateway;
  final secrets = _MemorySecretStore();
  final logger = RecordingDiagnosticsLogger();
  final links = <_FakeLink>[];
  DateTime now = DateTime.utc(2026, 10, 9, 12);
  List<int> Function() hostIds = () => [1, 2, 3];

  /// Configured MonkeyMux session per saved host; absent means none.
  final hostSessions = <int, String?>{};

  /// Notification preferences per saved host; absent means all on.
  final hostPrefs = <int, HostNotificationPrefs>{};

  /// Makes reading the hosts' settings fail while set.
  bool hostSettingsFail = false;
  final hostChanges = StreamController<void>.broadcast();
  bool terminalNotifications = true;
  final context = _MemoryContextStore();

  /// Saved host labels; absent ids get `host-<id>`.
  final hostLabels = <int, String>{};

  /// Changes a host's preferences as its edit screen would.
  Future<void> editHost(int hostId, HostNotificationPrefs prefs) async {
    hostPrefs[hostId] = prefs;
    hostChanges.add(null);
    await pumpEventQueue();
  }

  bool localPresenceSupported = true;
  final alertListeners = <int>{};
  final bridgesByHost = <int, List<String>>{};
  ProviderContainer? _container;

  ProviderContainer get container => _container ??= ProviderContainer(
    overrides: [
      agentAlertReaderProvider.overrideWithValue(
        nativeConsent
            ? readAgentAlertOptions
            : () async {
                onChoiceRead?.call();
                if (readFailure case final code?) {
                  throw PlatformException(code: code);
                }
                return options;
              },
      ),
      authServiceProvider.overrideWithValue(_UnlockedDevice()),
      pushNotificationsAvailableProvider.overrideWithValue(true),
      pushMessagingGatewayProvider.overrideWithValue(gateway),
      pushDeviceStoreProvider.overrideWithValue(
        PushDeviceStore(secrets: secrets),
      ),
      settingsServiceProvider.overrideWithValue(settings),
      diagnosticsLoggerProvider.overrideWithValue(logger),
      pushHostLinksProvider.overrideWithValue(() => List.of(links)),
      pushHostIdsProvider.overrideWithValue(() async => hostIds()),
      pushHostSettingsProvider.overrideWithValue(
        useHostDatabase
            ? HostRepository(
                database,
                SecretEncryptionService.forTesting(),
              ).getHostNotificationSettings
            : () async => {
                if (hostSettingsFail) ...throw StateError('hosts unreadable'),
                for (final id in hostIds())
                  id: (
                    sessionName: hostSessions[id],
                    endpoint: (
                      jumpHostId: null,
                      hostname: 'one.example',
                      port: 22,
                      username: 'demo',
                    ),
                    prefs: hostPrefs[id] ?? const HostNotificationPrefs(),
                  ),
              },
      ),
      pushHostPushWriterProvider.overrideWithValue((
        hostId, {
        required enabled,
      }) async {
        hostPrefs[hostId] = (hostPrefs[hostId] ?? const HostNotificationPrefs())
            .withPushWhenClosed(enabled: enabled);
        hostChanges.add(null);
      }),
      pushHostChangesProvider.overrideWithValue(() => hostChanges.stream),
      pushTerminalNotificationsEnabledProvider.overrideWithValue(
        () => terminalNotifications,
      ),
      pushNotificationChannelInstallerProvider.overrideWithValue(() async {}),
      pushNotificationContextStoreProvider.overrideWithValue(context),
      pushHostLabelsProvider.overrideWithValue(
        () async => {
          for (final id in hostIds()) id: hostLabels[id] ?? 'host-$id',
        },
      ),
      pushClockProvider.overrideWithValue(() => now),
      pushLocalPresenceSupportedProvider.overrideWithValue(
        localPresenceSupported,
      ),
      pushLocalAlertListenerProvider.overrideWithValue(alertListeners.contains),
      pushLocalBridgesProvider.overrideWithValue(
        (hostId) => bridgesByHost[hostId] ?? const <String>[],
      ),
    ],
  );

  PushNotificationController get controller =>
      container.read(pushNotificationControllerProvider.notifier);

  PushNotificationState get state =>
      container.read(pushNotificationControllerProvider);

  Future<void> start() async {
    container.read(pushNotificationControllerProvider);
    await pumpEventQueue();
  }

  /// Drops the controller and builds a new one over the same storage, as an
  /// app restart would.
  Future<void> restart() async {
    _container?.dispose();
    _container = null;
    await start();
  }

  Future<void> dispose() async {
    await pumpEventQueue();
    _container?.dispose();
    await hostChanges.close();
    await gateway.close();
    await database.close();
  }

  void expectLogsClean() {
    for (final event in logger.events) {
      expect(event.searchableText, isNot(contains(_fid)));
      expect(event.searchableText, isNot(contains(_ticket)));
      expect(event.searchableText, isNot(contains(_deviceId)));
    }
  }
}

/// Registers tests from push_notification_service_test.dart.
void registerDomainServicesPushPushNotificationServiceTests() {
  group('push_notification_service', () {
    late _Harness h;

    setUp(() => h = _Harness());
    tearDown(() => h.dispose());

    test(
      'question enrollment is independent, recipient-bound and fails closed',
      () async {
        final link = _FakeLink(connectionId: 9, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        Map last() =>
            link.commands.lastWhere(
                  (c) => c['type'] == 'push_register',
                )['push']!
                as Map;
        expect(last().containsKey('questionGrant'), isFalse);
        link.supportsQuestions = false;
        h.options = const AgentAlertOptions(epoch: 'fresh');
        await h.controller.syncNow();
        expect(last().containsKey('questionGrant'), isFalse);
        link.supportsQuestions = true;
        await h.controller.syncNow();
        expect(
          last()['questionGrant'] ==
              h.options.grant(_deviceId, last()['hostRef'] as String, 'main'),
          isTrue,
        );
        link.commands.clear();
        h.hostSettingsFail = true;
        await h.controller.syncNow();
        // An unreadable host cannot authorize even a generic registration.
        expect(link.types, isNot(contains('push_register')));
        expect(
          PushNotificationContext.decode(h.context.stored)?.deviceId,
          isNull,
        );
        h.expectLogsClean();
      },
    );

    for (final os in [TargetPlatform.android, TargetPlatform.iOS]) {
      test(
        'two enrolled aliases keep independent grants during a locked edit on $os',
        () async {
          TestWidgetsFlutterBinding.ensureInitialized();
          debugDefaultTargetPlatformOverride = os;
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          h
            ..options = const AgentAlertOptions(
              epoch: 'aaaaaaaa-2222-4333-8444-555555555555',
              quickReply: true,
            )
            ..useHostDatabase = true;
          final privacy = h.container.read(agentAlertOptionsProvider.notifier);
          final repo = HostRepository(
            h.database,
            SecretEncryptionService.forTesting(),
            alertPreferences: privacy,
          );
          Future<int> add(String label) => repo.insert(
            HostsCompanion.insert(
              label: label,
              hostname: 'one.example',
              username: 'demo',
              remoteMuxBackend: const Value('monkeyMux'),
              tmuxSessionName: const Value('main'),
            ),
          );
          final first = _FakeLink(connectionId: 9, hostId: await add('First'));
          final alias = _FakeLink(connectionId: 10, hostId: await add('Alias'));
          final prior = (await repo.getById(alias.hostId))!;
          h.links.addAll([first, alias]);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          Object? grant(_FakeLink link) =>
              (link.commands.lastWhere(
                    (e) => e['type'] == 'push_register',
                  )['push']!
                  as Map)['questionGrant'];
          final firstGrant = grant(first);
          final aliasGrant = grant(alias);
          expect(
            firstGrant != null &&
                aliasGrant != null &&
                firstGrant != aliasGrant,
            isTrue,
          );
          first.commands.clear();
          alias.commands.clear();
          h.readFailure = 'locked';
          expect(await repo.update(prior.copyWith(label: 'Edited')), isTrue);
          expect(
            await repo.updateFields(
              alias.hostId,
              const HostsCompanion(notes: Value('Edited')),
            ),
            isTrue,
          );
          h.hostChanges.add(null);
          await pumpEventQueue();
          await h.controller.syncNow();
          expect(first.types, isNot(contains('push_register')));
          expect(alias.types, isNot(contains('push_register')));
          expect(
            PushNotificationContext.decode(h.context.stored)?.deviceId,
            isNull,
          );
          h.readFailure = null;
          await h.controller.syncNow();
          expect(first.types, isNot(contains('push_register')));
          expect(alias.types, isNot(contains('push_register')));
          expect(
            PushNotificationContext.decode(h.context.stored)?.deviceId ==
                _deviceId,
            isTrue,
          );
          h.expectLogsClean();
        },
      );
    }

    test(
      'a locked alias rename leaves an unchanged registration alone',
      () async {
        final first = _FakeLink(connectionId: 9, hostId: 1);
        h.links.add(first);
        h.options = const AgentAlertOptions(epoch: 'fresh');
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        int registrations() =>
            first.commands.where((e) => e['type'] == 'push_register').length;
        bool granted(_FakeLink link) =>
            (link.commands.lastWhere(
                      (e) => e['type'] == 'push_register',
                    )['push']!
                    as Map)
                .containsKey('questionGrant');
        final initial = registrations();
        expect(granted(first), isTrue);

        h.readFailure = 'locked';
        final alias = _FakeLink(connectionId: 10, hostId: 2);
        h.links.add(alias);
        h.hostLabels[2] = 'New label';
        await h.editHost(2, const HostNotificationPrefs());
        await h.controller.syncNow();
        expect(granted(alias), isFalse);
        expect(
          PushNotificationContext.decode(h.context.stored)?.deviceId,
          isNull,
        );
        expect(registrations(), initial);

        h.readFailure = null;
        await h.controller.syncNow();
        expect(registrations(), initial);
        expect(granted(alias), isTrue);
        expect(
          PushNotificationContext.decode(h.context.stored)?.deviceId ==
              _deviceId,
          isTrue,
        );

        h.readFailure = 'locked';
        await h.editHost(1, const HostNotificationPrefs(agentAttention: false));
        await h.controller.syncNow();
        expect(granted(first), isFalse);
        h.readFailure = 'unavailable';
        await h.controller.syncNow();
        expect(granted(alias), isFalse);
        h.expectLogsClean();
      },
    );

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      for (final marker in [
        SettingKeys.pushPreviewResetPending,
        SettingKeys.pushOptOutPending,
      ]) {
        test(
          'local consent waits for $marker before push startup on $platform',
          () async {
            await h.settings.setBool(marker, value: true);
            await h.settings.preload();
            h.options = const AgentAlertOptions(epoch: 'old', quickReply: true);
            final privacy = h.container.read(
              agentAlertOptionsProvider.notifier,
            );
            await privacy.refresh();
            expect(
              h.container.read(agentAlertOptionsProvider).previews,
              isFalse,
            );
            expect((await privacy.read(1)).quickReply, isFalse);
            expect(
              h.container.read(pushNotificationControllerProvider.exists),
              isFalse,
            );
            expect(h.gateway.calls, isEmpty);
          },
        );
      }

      test(
        'a failed direct revoke stays private across restart before push on $platform',
        () async {
          TestWidgetsFlutterBinding.ensureInitialized();
          debugDefaultTargetPlatformOverride = platform;
          var refuse = false;
          String? stored;
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                ..setMockMethodCallHandler(notificationPrivacyChannel, (
                  call,
                ) async {
                  if (call.method == 'read') return stored;
                  if (refuse) throw PlatformException(code: 'unavailable');
                  stored = call.method == 'disable'
                      ? null
                      : call.arguments as String;
                  return true;
                });
          addTearDown(() {
            messenger.setMockMethodCallHandler(
              notificationPrivacyChannel,
              null,
            );
            debugDefaultTargetPlatformOverride = null;
          });
          h.nativeConsent = true;
          await h.settings.preload();
          final privacy = h.container.read(agentAlertOptionsProvider.notifier);
          await privacy.set(previews: true, quickReply: true);
          final old = stored;
          expect(old != null, isTrue);
          h.context.stored = 'existing-context';
          refuse = true;
          final revoked = privacy.revoke();
          expect(
            h.container.read(agentAlertOptionsProvider).quickReply,
            isFalse,
          );
          await expectLater(revoked, throwsA(isA<PlatformException>()));
          expect(stored == old, isTrue);
          expect(h.context.stored, isNull);
          expect(
            await h.settings.getBool(SettingKeys.pushPreviewResetPending),
            isTrue,
          );
          final settings = SettingsService(h.database);
          await settings.preload();
          final reopened = ProviderContainer(
            overrides: [
              settingsServiceProvider.overrideWithValue(settings),
              authServiceProvider.overrideWithValue(_UnlockedDevice()),
            ],
          );
          addTearDown(reopened.dispose);
          final fresh = reopened.read(agentAlertOptionsProvider.notifier);
          await fresh.refresh();
          expect((await fresh.read(1)).previews, isFalse);
          expect(
            reopened.read(pushNotificationControllerProvider.exists),
            isFalse,
          );
          refuse = false;
          await fresh.set(previews: true, quickReply: false);
          expect(stored != old, isTrue);
          expect(
            await settings.getBool(SettingKeys.pushPreviewResetPending),
            isFalse,
          );
          h.settings.clearCache();
          await h.restart();
          expect(
            (await h.container.read(agentAlertOptionsProvider.notifier).read(1))
                .previews,
            isTrue,
          );
          expect(h.gateway.calls, isEmpty);
        },
      );

      for (final step in [
        'complete',
        'pending',
        'disabled',
        'failed deletion',
        'still locked',
      ]) {
        test(
          'push opt-out requires fresh preview consent on $platform after $step',
          () async {
            TestWidgetsFlutterBinding.ensureInitialized();
            debugDefaultTargetPlatformOverride = platform;
            String? stored;
            var refuse = false;
            final messenger =
                TestDefaultBinaryMessengerBinding
                    .instance
                    .defaultBinaryMessenger
                  ..setMockMethodCallHandler(notificationPrivacyChannel, (
                    call,
                  ) async {
                    if (call.method == 'read') return stored;
                    if (refuse) throw PlatformException(code: 'unavailable');
                    stored = call.method == 'disable'
                        ? null
                        : call.arguments as String;
                    return true;
                  });
            addTearDown(() {
              messenger.setMockMethodCallHandler(
                notificationPrivacyChannel,
                null,
              );
              debugDefaultTargetPlatformOverride = null;
            });
            h.nativeConsent = true;
            final link = _FakeLink(connectionId: 9, hostId: 1);
            h.links.add(link);
            bool hasGrant() =>
                (link.commands.lastWhere(
                          (e) => e['type'] == 'push_register',
                        )['push']!
                        as Map)
                    .containsKey('questionGrant');
            Future<void> choose() async {
              await h.container
                  .read(agentAlertOptionsProvider.notifier)
                  .set(previews: true, quickReply: true);
              await h.controller.syncNow();
              expect(hasGrant(), isTrue);
            }

            await h.start();
            await h.controller.enable();
            await choose();
            final initial = stored;
            refuse = step == 'failed deletion' || step == 'still locked';
            if (step == 'pending' || step == 'disabled') {
              await h.settings.setBool(
                'push_notifications_opt_out_pending',
                value: true,
              );
              if (step == 'disabled') {
                await h.settings.setBool(
                  'push_notifications_enabled',
                  value: false,
                );
              }
            } else {
              await h.controller.disable();
              expect(
                h.container.read(agentAlertOptionsProvider).quickReply,
                isFalse,
              );
              expect(
                await h.settings.getBool(SettingKeys.pushPreviewResetPending),
                refuse,
              );
            }
            if (step != 'complete') await h.restart();
            expect(h.state.enabled, isFalse);
            expect(h.context.stored, isNull);
            expect(h.secrets.values, isEmpty);
            if (step != 'still locked') refuse = false;
            link.commands.clear();
            await h.controller.enable();
            await h.controller.syncNow();
            expect(h.state.enabled, isTrue);
            expect(hasGrant(), isFalse);
            expect(
              PushNotificationContext.decode(h.context.stored)?.deviceId,
              isNull,
            );
            refuse = false;
            await choose();
            expect(stored != initial, isTrue);
            expect(
              await h.settings.getBool(SettingKeys.pushPreviewResetPending),
              isFalse,
            );
            h.expectLogsClean();
          },
        );
      }
    }

    test('nothing contacts FCM or hosts before opt-in', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      await h.start();
      await h.controller.syncNow();
      h.controller.reportVisibility(foreground: true, viewedHostId: 1);
      await pumpEventQueue();

      expect(h.state.loaded, isTrue);
      expect(h.state.enabled, isFalse);
      expect(h.gateway.calls, isEmpty);
      expect(link.commands, isEmpty);
      expect(h.secrets.values, isEmpty);
    });

    test(
      'opting in registers the device and hands the ticket to live hosts',
      () async {
        final link = _FakeLink(connectionId: 10, hostId: 2);
        h.links.add(link);
        await h.start();

        expect(await h.controller.enable(), isNull);
        await h.controller.syncNow();

        expect(h.state.enabled, isTrue);
        expect(h.gateway.calls, [
          'requestPermission',
          'autoInit:true',
          'registerInstallation',
          'register',
        ]);
        expect(h.gateway.registrations.single['fid'], _fid);
        final stored = await PushDeviceStore(secrets: h.secrets).load();
        expect(stored!.deviceId, _deviceId);
        expect(stored.ticket, _ticket);

        expect(h.state.registeredHostIds, {2});
        final register = link.commands.firstWhere(
          (command) => command['type'] == 'push_register',
        );
        final push = register['push']! as Map<String, Object?>;
        expect(push['deviceId'], _deviceId);
        expect(push['ticket'], _ticket);
        expect(push['publicKey'], stored.keyPair.encodedPublicKey);
        expect(
          push['hostRef'],
          await derivePushHostRef(hostRefKey: stored.hostRefKey, hostId: 2),
        );
        expect(push.toString(), isNot(contains(_fid)));
        final presence = link.commands.lastWhere(
          (command) => command['type'] == 'push_presence',
        );
        expect(presence['clientId'], 'client-10');
        expect((presence['push']! as Map)['foreground'], isFalse);

        // An idle device says so once; a watching device heartbeats.
        link.commands.clear();
        await h.controller.syncNow();
        expect(link.commands, isEmpty);
        h.controller.reportVisibility(foreground: true, viewedHostId: 2);
        await h.controller.syncNow();
        await h.controller.syncNow();
        expect(link.types.length, greaterThanOrEqualTo(2));
        for (final command in link.commands) {
          expect(command['type'], 'push_presence');
          expect((command['push']! as Map)['foreground'], isTrue);
        }
        h.expectLogsClean();
      },
    );

    test(
      'declined permission leaves no FCM registration, key or ticket',
      () async {
        h.gateway.permission = false;
        await h.start();

        expect(await h.controller.enable(), PushSetupFailure.permissionDenied);

        expect(h.state.enabled, isFalse);
        expect(h.state.failure, PushSetupFailure.permissionDenied);
        expect(h.gateway.calls, isNot(contains('registerInstallation')));
        expect(h.secrets.values, isEmpty);
        expect(await h.settings.getBool('push_notifications_enabled'), isFalse);
      },
    );

    test(
      'a failed registration unregisters from FCM and deletes the new key',
      () async {
        h.gateway.registerError = const PushSetupException(
          PushSetupFailure.appCheckFailed,
        );
        await h.start();

        expect(await h.controller.enable(), PushSetupFailure.appCheckFailed);

        expect(
          h.gateway.calls,
          containsAllInOrder(['autoInit:false', 'unregisterInstallation']),
        );
        // No host got a ticket, so the installation other SDKs share is kept.
        expect(h.gateway.calls, isNot(contains('deleteInstallation')));
        expect(h.secrets.values, isEmpty);
        expect(h.state.enabled, isFalse);
      },
    );

    test(
      'a failed opt-in that cannot unregister deletes the installation later',
      () async {
        h.gateway
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          )
          ..unregisterError = Exception('offline');
        await h.start();

        expect(await h.controller.enable(), PushSetupFailure.appCheckFailed);
        expect(
          await h.settings.getBool('push_notifications_token_delete_pending'),
          isTrue,
        );

        h.gateway.calls.clear();
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.calls, ['autoInit:false', 'deleteInstallation']);
      },
    );

    test('a missing FID is reported and cleaned up', () async {
      h.gateway.fid = null;
      await h.start();

      expect(await h.controller.enable(), PushSetupFailure.tokenUnavailable);
      expect(h.gateway.calls, isNot(contains('register')));
      expect(h.secrets.values, isEmpty);
    });

    test(
      'context recovery never restores an obsolete write after deletion',
      () async {
        h.options = const AgentAlertOptions(epoch: 'original');
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(
          PushNotificationContext.decode(h.context.stored)?.deviceId != null,
          isTrue,
        );

        final writing = Completer<void>();
        final release = Completer<void>();
        h.context.beforeWrite = () async {
          h.context.beforeWrite = null;
          writing.complete();
          await release.future;
        };
        h.hostLabels[1] = 'Updated';
        h.hostChanges.add(null);
        await writing.future.timeout(const Duration(seconds: 5));
        h.readFailure = 'locked';
        final privacy = h.container.read(agentAlertOptionsProvider.notifier);
        final change = privacy.changeEnrollment(1, () async {});
        await pumpEventQueue();
        release.complete();
        await change;
        await pumpEventQueue();
        expect(
          PushNotificationContext.decode(h.context.stored)?.deviceId == null,
          isTrue,
        );
      },
    );

    test('the phone keeps what it needs to show a push while the app is '
        'closed, and drops it on opt-out', () async {
      h.hostLabels[2] = 'build-box';
      await h.start();
      expect(h.context.stored, isNull);
      await h.controller.enable();
      await h.controller.syncNow();

      final stored = await PushDeviceStore(secrets: h.secrets).load();
      final context = PushNotificationContext.decode(h.context.stored);
      expect(context, isNotNull);
      expect(context!.seed, stored!.keyPair.seed);
      final buildBox = await derivePushHostRef(
        hostRefKey: stored.hostRefKey,
        hostId: 2,
      );
      expect(context.hosts[buildBox], 'build-box');
      expect(context.hosts, hasLength(3));
      // A push for the host lands in the app's own slot for its window.
      expect(context.hostIds[buildBox], 2);
      expect(context.hostIds, hasLength(3));

      // Unchanged hosts are not written again on every sync.
      final writes = h.context.writes;
      await h.controller.syncNow();
      expect(h.context.writes, writes);

      // A renamed host is.
      h.hostLabels[2] = 'gpu-rig';
      h.hostChanges.add(null);
      await pumpEventQueue();
      await h.controller.syncNow();
      expect(
        PushNotificationContext.decode(h.context.stored)!.hosts[buildBox],
        'gpu-rig',
      );

      // What each host may push now, which the phone applies to a push its
      // registration still asks for.
      Set<String>? allowed() =>
          PushNotificationContext.decode(h.context.stored)!.allowed[buildBox];
      expect(allowed(), {'attention', 'finished', 'bell', 'notice'});
      h.terminalNotifications = false;
      await h.editHost(2, const HostNotificationPrefs(agentFinished: false));
      await h.controller.syncNow();
      expect(allowed(), {'attention', 'bell'});

      // A change whose read fails is written once a read succeeds again.
      h.hostSettingsFail = true;
      await h.editHost(2, const HostNotificationPrefs());
      await h.controller.syncNow();
      expect(allowed(), {'attention', 'bell'});
      h.hostSettingsFail = false;
      await h.controller.syncNow();
      expect(allowed(), {'attention', 'finished', 'bell'});

      await h.editHost(
        2,
        const HostNotificationPrefs().withPushWhenClosed(enabled: false),
      );
      await h.controller.syncNow();
      expect(allowed(), isEmpty);

      await h.controller.disable();
      expect(h.context.stored, isNull);
      h.expectLogsClean();
    });

    test('opting out unregisters reachable hosts, remembers the rest and '
        'deletes the key', () async {
      final online = _FakeLink(connectionId: 10, hostId: 1);
      final offline = _FakeLink(connectionId: 11, hostId: 2);
      h.links.addAll([online, offline]);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      expect(offline.types, contains('push_register'));

      h.links.remove(offline);
      await h.controller.disable();

      expect(h.state.enabled, isFalse);
      expect(h.state.registeredHostIds, isEmpty);
      expect(online.types.last, 'push_unregister');
      expect((online.commands.last['push']! as Map)['deviceId'], _deviceId);
      expect(
        h.gateway.calls,
        containsAllInOrder(['autoInit:false', 'deleteInstallation']),
      );
      expect(h.secrets.values, isEmpty);
      expect(await h.settings.getBool('push_notifications_enabled'), isFalse);

      // After a restart the unreachable host is cleaned up on its next attach,
      // even though push is now off.
      await h.restart();
      offline.commands.clear();
      h.links.add(offline);
      await h.controller.syncNow();
      expect(offline.types, ['push_unregister']);
      expect((offline.commands.single['push']! as Map)['deviceId'], _deviceId);

      offline.commands.clear();
      await h.controller.syncNow();
      expect(offline.commands, isEmpty);
      h.expectLogsClean();
    });

    test('turning a host off unregisters it and stops registering', () async {
      final first = _FakeLink(connectionId: 10, hostId: 1);
      final second = _FakeLink(connectionId: 11, hostId: 2);
      h.links.addAll([first, second]);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();

      await h.controller.setHostEnabled(2, enabled: false);
      expect(h.state.disabledHostIds, {2});
      expect(second.types.last, 'push_unregister');

      second.commands.clear();
      first.commands.clear();
      await h.controller.syncNow();
      expect(second.commands, isEmpty);
      expect(first.commands, isEmpty);

      await h.controller.setHostEnabled(2, enabled: true);
      await h.controller.syncNow();
      expect(second.types, contains('push_register'));

      // The choice survives a restart.
      await h.controller.setHostEnabled(1, enabled: false);
      await h.restart();
      expect(h.state.disabledHostIds, {1});
      expect(h.state.enabled, isTrue);
    });

    test('an unregister an older helper refused stays pending', () async {
      // The saved host registered through an updated session; only a session
      // on an older helper is connected when it is turned off.
      final updated = _FakeLink(connectionId: 10, hostId: 1, sessionName: 'a');
      h.links.add(updated);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      h.links.remove(updated);
      final older = _FakeLink(connectionId: 11, hostId: 1, sessionName: 'b')
        ..unsupported = true;
      h.links.add(older);

      await h.controller.setHostEnabled(1, enabled: false);
      await h.controller.syncNow();
      // Refused when turned off, and retried by the next sync.
      expect(
        older.types.where((type) => type == 'push_unregister').length,
        greaterThanOrEqualTo(2),
      );

      // An updated session removes it.
      older.unsupported = false;
      await h.controller.syncNow();
      older.commands.clear();
      await h.controller.syncNow();
      expect(older.commands, isEmpty);
    });

    test('a new FID is registered again and resent to hosts', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      link.commands.clear();

      h.gateway
        ..fid = 'fid-refreshed'
        ..registered.add('fid-refreshed');
      await pumpEventQueue();
      await h.controller.syncNow();

      expect(h.gateway.registrations.last['fid'], 'fid-refreshed');
      expect(h.gateway.registrations.last['deviceId'], _deviceId);
      final register = link.commands.firstWhere(
        (command) => command['type'] == 'push_register',
      );
      expect((register['push']! as Map)['ticket'], '$_ticket-2');
    });

    test('a helper without push support is not asked again', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1)..unsupported = true;
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      expect(link.types, ['push_register']);

      await h.controller.syncNow();
      expect(link.types, ['push_register']);
      expect(await h.controller.sendTest(), PushTestOutcome.hostNeedsUpdate);
    });

    test('presence says foreground only for the host on screen', () async {
      final first = _FakeLink(connectionId: 10, hostId: 1);
      final second = _FakeLink(connectionId: 11, hostId: 2);
      h.links.addAll([first, second]);
      h.alertListeners.add(11);
      await h.start();
      await h.controller.enable();
      h.controller.reportVisibility(foreground: true, viewedHostId: 2);
      await h.controller.syncNow();

      bool foregroundOf(_FakeLink link) =>
          (link.commands.lastWhere(
                    (command) => command['type'] == 'push_presence',
                  )['push']!
                  as Map)['foreground']!
              as bool;
      expect(foregroundOf(first), isFalse);
      expect(foregroundOf(second), isTrue);

      h.controller.reportVisibility(foreground: false);
      await pumpEventQueue();
      await h.controller.syncNow();
      expect(foregroundOf(second), isFalse);
      // In the background the app says it raises its own notifications, and
      // keeps saying so while it is alive.
      final local = second.commands.lastWhere(
        (command) => command['type'] == 'push_presence',
      );
      expect((local['push']! as Map)['local'], isTrue);
      second.commands.clear();
      await h.controller.syncNow();
      expect(second.types, ['push_presence']);
    });

    group('per-host notification settings', () {
      Map<String, Object?> lastOf(_FakeLink link, String type) =>
          link.commands.lastWhere((command) => command['type'] == type)['push']!
              as Map<String, Object?>;

      test('a registration carries the host\'s notification kinds', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.hostPrefs[1] = const HostNotificationPrefs(agentFinished: false);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(lastOf(link, 'push_register')['events'], [
          'attention',
          'bell',
          'notice',
        ]);

        // Turning a kind back on in the host's edit screen registers again.
        link.commands.clear();
        await h.editHost(1, const HostNotificationPrefs());
        await h.controller.syncNow();
        expect(lastOf(link, 'push_register')['events'], [
          'attention',
          'finished',
          'bell',
          'notice',
        ]);
        link.commands.clear();
        await h.controller.syncNow();
        expect(link.types, isNot(contains('push_register')));
      });

      test(
        'turning push off in the host\'s edit screen unregisters it',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          expect(h.state.registeredHostIds, {1});

          await h.editHost(
            1,
            const HostNotificationPrefs().withPushWhenClosed(enabled: false),
          );
          await h.controller.syncNow();
          expect(h.state.disabledHostIds, {1});
          expect(link.types, contains('push_unregister'));
          expect(h.state.registeredHostIds, isEmpty);

          // And back on.
          link.commands.clear();
          await h.editHost(1, const HostNotificationPrefs());
          await h.controller.syncNow();
          expect(h.state.disabledHostIds, isEmpty);
          expect(link.types, contains('push_register'));
        },
      );

      test('a helper that cannot filter is not left sending what was turned '
          'off', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1)
          ..filtersEvents = false;
        h.links.add(link);
        h.hostPrefs[1] = const HostNotificationPrefs(windowAlerts: false);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(
          link.types,
          containsAllInOrder(['push_register', 'push_unregister']),
        );
        expect(h.state.registeredHostIds, isEmpty);
        expect(await h.controller.sendTest(), PushTestOutcome.hostNeedsUpdate);

        // With nothing turned off, the same helper is fine.
        final allOn = _FakeLink(connectionId: 11, hostId: 2)
          ..filtersEvents = false;
        h.links.add(allOn);
        await h.controller.syncNow();
        expect(allOn.types, contains('push_register'));
        expect(allOn.types, isNot(contains('push_unregister')));
      });

      test('a take-back that fails is retried until it lands', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1)
          ..filtersEvents = false
          ..failUnregister = true;
        h.links.add(link);
        h.hostPrefs[1] = const HostNotificationPrefs(windowAlerts: false);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(
          await h.settings.getString('push_notifications_pending_unregister'),
          contains('"1"'),
        );
        link
          ..failUnregister = false
          ..commands.clear();
        await h.controller.syncNow();
        expect(link.types, contains('push_unregister'));
        expect(
          await h.settings.getString('push_notifications_pending_unregister'),
          '{}',
        );
      });

      test(
        'a queued unregister that lands late does not leave a turned-back-on '
        'host unregistered',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          // Turned off while the unregister cannot get through, then on again.
          link.failUnregister = true;
          await h.controller.setHostEnabled(1, enabled: false);
          await h.controller.setHostEnabled(1, enabled: true);
          await h.controller.syncNow();
          // The queued unregister finally lands; the host must be registered
          // again in the same sync, not left without a registration.
          link
            ..failUnregister = false
            ..commands.clear();
          await h.controller.syncNow();
          expect(
            link.types.where((t) => t != 'push_presence'),
            containsAllInOrder(['push_unregister', 'push_register']),
          );
        },
      );

      test('a host turned off by a run that ended mid-way is unregistered at '
          'the next start', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(h.state.registeredHostIds, {1});
        // The host row says off, but the app stopped before unregistering.
        h.hostPrefs[1] = const HostNotificationPrefs().withPushWhenClosed(
          enabled: false,
        );
        link.commands.clear();
        await h.restart();
        await h.controller.syncNow();
        expect(link.types, contains('push_unregister'));
        expect(h.state.disabledHostIds, {1});
        expect(h.state.registeredHostIds, isEmpty);
      });

      test('program notifications are left out of every registration while '
          'the app-wide switch is off', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.terminalNotifications = false;
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(lastOf(link, 'push_register')['events'], [
          'attention',
          'finished',
          'bell',
        ]);
      });

      test('setHostEnabled saves the choice on the host', () async {
        await h.start();
        await h.controller.enable();
        await h.controller.setHostEnabled(2, enabled: false);
        expect(h.hostPrefs[2]!.pushWhenClosed, isFalse);
        await h.restart();
        expect(h.state.disabledHostIds, {2});
      });

      test('the background claims follow the host\'s kinds and the app-wide '
          'switch for program notifications', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.alertListeners.add(10);
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: false);
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(lastOf(link, 'push_presence'), containsPair('alerts', true));
        expect(lastOf(link, 'push_presence'), containsPair('notices', true));

        // The app shows no program notifications while the app-wide switch is
        // off, so the host keeps pushing them.
        h.terminalNotifications = false;
        await h.editHost(1, const HostNotificationPrefs(windowAlerts: false));
        await h.controller.syncNow();
        final presence = lastOf(link, 'push_presence');
        expect(presence['local'], isFalse);
        expect(presence, isNot(contains('alerts')));
      });
    });

    test('sendTest reports what happened', () async {
      await h.start();
      await h.controller.enable();
      expect(await h.controller.sendTest(), PushTestOutcome.noConnectedHost);

      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      expect(await h.controller.sendTest(), PushTestOutcome.sent);
      expect(
        (link.commands.lastWhere(
              (command) => command['type'] == 'push_test',
            )['push']!
            as Map)['deviceId'],
        _deviceId,
      );
      link.testResult = 'rate_limited';
      expect(await h.controller.sendTest(), PushTestOutcome.rateLimited);
      link.testResult = 'unregistered';
      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationRejected,
      );
    });

    test(
      'one connection per saved host registers: its configured session',
      () async {
        // Saved host 1 is configured for "alpha"; a notification tap opened a
        // second connection to "beta". The machine keeps one registration per
        // saved host, so only the configured session's connection registers and
        // the two never take the registration from each other.
        h.hostSessions[1] = 'alpha';
        final beta = _FakeLink(
          connectionId: 12,
          hostId: 1,
          sessionName: 'beta',
        );
        final alpha = _FakeLink(
          connectionId: 11,
          hostId: 1,
          sessionName: 'alpha',
        );
        h.links.addAll([beta, alpha]);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(alpha.types, contains('push_register'));
        expect(beta.types, isNot(contains('push_register')));
        expect(beta.types, contains('push_presence'));

        // Without a connection on the configured session, the newest registers.
        h.links.remove(alpha);
        await h.controller.syncNow();
        expect(beta.types, contains('push_register'));
      },
    );

    test('a saved host without a configured session registers its newest '
        'connection only', () async {
      final older = _FakeLink(connectionId: 21, hostId: 2, sessionName: 'one');
      final newer = _FakeLink(connectionId: 22, hostId: 2, sessionName: 'two');
      h.links.addAll([older, newer]);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      expect(newer.types, contains('push_register'));
      expect(older.types, isNot(contains('push_register')));
    });

    test(
      'a connection that becomes the registrant again registers again',
      () async {
        // The older connection registered first; the newer one then took the
        // registration to its session. When the newer one closes, the older one
        // must register again rather than trust what it sent before.
        final older = _FakeLink(
          connectionId: 21,
          hostId: 2,
          sessionName: 'one',
        );
        final newer = _FakeLink(
          connectionId: 22,
          hostId: 2,
          sessionName: 'two',
        );
        h.links.add(older);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        h.links.add(newer);
        await h.controller.syncNow();
        expect(newer.types, contains('push_register'));
        older.commands.clear();

        h.links.remove(newer);
        await h.controller.syncNow();
        expect(older.types, contains('push_register'));
      },
    );

    test('a connection to a helper too old for push leaves the registration '
        'to another connection of its saved host', () async {
      final current = _FakeLink(
        connectionId: 21,
        hostId: 2,
        sessionName: 'one',
      );
      final outdated = _FakeLink(
        connectionId: 22,
        hostId: 2,
        sessionName: 'two',
      )..unsupported = true;
      h.links.addAll([current, outdated]);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      await h.controller.syncNow();
      expect(outdated.types, contains('push_register'));
      expect(current.types, contains('push_register'));
      expect(await h.controller.sendTest(), PushTestOutcome.sent);
    });

    test('a test the machine has no registration for registers again without '
        'renewing the ticket', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      final renewals = h.gateway.registrations.length;
      link.commands.clear();
      link.testResults.add('not_registered');

      expect(await h.controller.sendTest(), PushTestOutcome.sent);
      expect(
        link.types,
        containsAllInOrder(['push_test', 'push_register', 'push_test']),
      );
      expect(h.gateway.registrations, hasLength(renewals));
    });

    group('review round 1', () {
      test('an offline opt-out still turns auto-init off and retries the '
          'FCM unregistration', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        h.gateway.deleteError = Exception('offline');
        h.gateway.calls.clear();

        await h.controller.disable();

        expect(h.gateway.calls, ['autoInit:false', 'deleteInstallation']);
        expect(
          await h.settings.getBool('push_notifications_token_delete_pending'),
          isTrue,
        );
        expect(h.secrets.values, isEmpty);

        // Later, with the network back, a sync unregisters from FCM.
        h.gateway
          ..deleteError = null
          ..calls.clear();
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.calls, ['autoInit:false', 'deleteInstallation']);
        expect(
          await h.settings.getBool('push_notifications_token_delete_pending'),
          isFalse,
        );

        // The pending deletion survives a restart.
        h.gateway.deleteError = Exception('offline');
        await h.settings.setBool(
          'push_notifications_token_delete_pending',
          value: true,
        );
        await h.restart();
        await pumpEventQueue();
        // The first attempt at start fails (still offline); a later one works.
        expect(h.gateway.calls, contains('deleteInstallation'));
        h.gateway
          ..deleteError = null
          ..calls.clear();
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.calls, ['autoInit:false', 'deleteInstallation']);
      });

      test(
        'a failed opt-in still unregisters from FCM when auto-init fails',
        () async {
          h.gateway
            ..registerError = const PushSetupException(
              PushSetupFailure.registrationFailed,
            )
            ..autoInitOffError = Exception('plugin');
          await h.start();
          expect(
            await h.controller.enable(),
            PushSetupFailure.registrationFailed,
          );
          expect(
            h.gateway.calls,
            containsAllInOrder(['autoInit:false', 'unregisterInstallation']),
          );
          expect(
            await h.settings.getBool(
              'push_notifications_auto_init_disable_pending',
            ),
            isTrue,
          );
          expect(
            await h.settings.getBool('push_notifications_token_delete_pending'),
            isFalse,
          );
        },
      );

      test('turning a host off waits for a registration in flight', () async {
        final link = _FakeLink(connectionId: 10, hostId: 2);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        // A refreshed ticket makes the next sync register again, slowly.
        link
          ..commands.clear()
          ..registerGate = Completer<void>();
        h.gateway
          ..fid = 'fid-rotated'
          ..registered.add('fid-rotated');
        await pumpEventQueue();
        expect(link.types, ['push_register']);
        final sync = h.controller.syncNow();

        final hostOff = h.controller.setHostEnabled(2, enabled: false);
        await pumpEventQueue();
        expect(link.types, ['push_register'], reason: 'unregister overtook it');
        link.registerGate!.complete();
        await Future.wait([sync, hostOff]);

        expect(link.types.last, 'push_unregister');
        final unregister = link.commands.last['push']! as Map;
        expect(unregister['deviceId'], _deviceId);
        expect(unregister['hostRef'], isNotNull);
        link.commands.clear();
        await h.controller.syncNow();
        expect(link.commands, isEmpty);
      });

      test('an FID that rotated while the app was closed is registered at '
          'start', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();

        h.gateway.fid = 'fid-rotated-while-closed';
        await h.restart();
        await pumpEventQueue();
        await h.controller.syncNow();

        expect(h.gateway.registrations.last['fid'], 'fid-rotated-while-closed');
        final registers = link.commands.where(
          (command) => command['type'] == 'push_register',
        );
        expect((registers.last['push']! as Map)['ticket'], '$_ticket-2');
      });

      test('a resume during an opt-out cannot register with FCM after it', () async {
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: false);
        await pumpEventQueue();
        final gate = Completer<void>();
        h.gateway
          ..registrationGate = gate
          ..calls.clear();

        h.controller.reportVisibility(foreground: true);
        await pumpEventQueue();
        expect(h.gateway.calls, ['registerInstallation']);
        final disabling = h.controller.disable();
        await pumpEventQueue();
        // The opt-out waits for the registration in flight instead of deleting
        // the installation underneath it.
        expect(h.gateway.calls, isNot(contains('deleteInstallation')));

        gate.complete();
        await disabling;
        expect(h.gateway.calls.last, 'deleteInstallation');
        expect(
          h.gateway.calls.where((call) => call == 'registerInstallation'),
          hasLength(1),
        );
      });

      test('a failed re-registration is retried', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();

        h.gateway
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          )
          ..fid = 'fid-rotated'
          ..registered.add('fid-rotated');
        await pumpEventQueue();
        expect(h.gateway.registrations.last['fid'], 'fid-rotated');
        final failures = h.gateway.registrations.length;

        // Too soon: not retried yet.
        h.gateway.registerError = null;
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(failures));

        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(h.gateway.registrations, hasLength(failures + 1));
        final registers = link.commands.where(
          (command) => command['type'] == 'push_register',
        );
        expect((registers.last['push']! as Map)['ticket'], '$_ticket-2');
      });

      test('tickets are renewed weekly when the app comes back', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        final registrations = h.gateway.registrations.length;
        h.controller.reportVisibility(foreground: false);
        h.now = h.now.add(pushTicketRefreshAge);
        h.controller.reportVisibility(foreground: true);
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(h.gateway.registrations, hasLength(registrations + 1));
      });

      test('a renewal keeps the keys when the store lost them', () async {
        await h.start();
        await h.controller.enable();
        String seed() =>
            (jsonDecode(h.secrets.values.values.single) as Map)['seed']!
                as String;
        final original = seed();
        // Hosts still hold tickets sealed to these keys for this FID.
        h.secrets.values.clear();
        final registrations = h.gateway.registrations.length;
        h.controller.reportVisibility(foreground: false);
        h.now = h.now.add(pushTicketRefreshAge);
        h.controller.reportVisibility(foreground: true);
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(registrations + 1));
        expect(seed(), original);
      });

      test('a ticket from a build that could not show data-only pushes is '
          'renewed', () async {
        await h.start();
        await h.controller.enable();
        expect(h.gateway.appNotificationFlags, [true]);
        // What a build before data-only pushes stored.
        final store = PushDeviceStore(secrets: h.secrets);
        final stored = (await store.load())!;
        expect(stored.appNotifications, isTrue);
        await store.save(
          PushDeviceSecrets(
            keyPair: stored.keyPair,
            hostRefKey: stored.hostRefKey,
            deviceId: stored.deviceId,
            ticket: stored.ticket,
            tokenFingerprint: stored.tokenFingerprint,
            ticketIssuedAt: stored.ticketIssuedAt,
          ),
        );
        await h.restart();
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(h.gateway.appNotificationFlags, [true, true]);
        expect((await store.load())!.appNotifications, isTrue);
      });

      test('a host that refused the ticket gets a new one', () async {
        for (final (result, unregisters) in [
          ('stale_ticket', false),
          ('token_unregistered', true),
        ]) {
          final harness = _Harness();
          addTearDown(harness.dispose);
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..registerResult = result;
          harness.links.add(link);
          await harness.start();
          await harness.controller.enable();
          harness.gateway.calls.clear();
          await harness.controller.syncNow();
          await pumpEventQueue();
          await harness.controller.syncNow();

          expect(harness.gateway.calls, contains('register'), reason: result);
          expect(
            harness.gateway.calls.contains('unregisterInstallation'),
            unregisters,
            reason: result,
          );
          final registers = link.commands
              .where((command) => command['type'] == 'push_register')
              .toList();
          expect(registers, hasLength(2), reason: result);
          expect(
            (registers.last['push']! as Map)['ticket'],
            '$_ticket-2',
            reason: result,
          );
        }
      });

      test('presence follows the connection on screen, not the host', () async {
        final first = _FakeLink(
          connectionId: 10,
          hostId: 1,
          sessionName: 'build',
        );
        final second = _FakeLink(
          connectionId: 11,
          hostId: 1,
          sessionName: 'review',
        );
        h.links.addAll([first, second]);
        await h.start();
        await h.controller.enable();

        bool? viewing(_FakeLink link) {
          final presence = link.commands.where(
            (command) => command['type'] == 'push_presence',
          );
          return presence.isEmpty
              ? null
              : (presence.last['push']! as Map)['foreground'] as bool;
        }

        h.controller.reportVisibility(
          foreground: true,
          viewedHostId: 1,
          viewedConnectionId: 11,
        );
        await h.controller.syncNow();
        expect(viewing(first), isFalse);
        expect(viewing(second), isTrue);

        // Without the connection id, two connections to one host are
        // ambiguous: neither suppresses pushes.
        h.controller.reportVisibility(foreground: true, viewedHostId: 1);
        await h.controller.syncNow();
        expect(viewing(first), isFalse);
        expect(viewing(second), isFalse);
      });

      test(
        'an idle attach cannot overwrite the viewed attach on the same server',
        () async {
          final reports = <bool>[];
          final first = _FakeLink(connectionId: 10, hostId: 1)
            ..presenceReports = reports;
          final second = _FakeLink(connectionId: 11, hostId: 1)
            ..presenceReports = reports;
          h.links.addAll([first, second]);
          await h.start();
          await h.controller.enable();
          for (final connectionId in [11, 10]) {
            reports.clear();
            h.controller.reportVisibility(
              foreground: true,
              viewedHostId: 1,
              viewedConnectionId: connectionId,
            );
            await h.controller.syncNow();
            expect(reports, isNotEmpty);
            expect(
              reports.skipWhile((viewing) => !viewing),
              everyElement(isTrue),
            );
            expect(reports.last, isTrue);
          }
        },
      );

      test(
        'foreground alerts are kept unless that session is on screen',
        () async {
          final link = _FakeLink(
            connectionId: 10,
            hostId: 2,
            activeWindowId: '@4',
          );
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          const alert = PushNavigationTarget(
            hostId: 2,
            kind: PushEventKind.alert,
            sessionName: 'main',
            windowId: '@5',
          );
          // Connected, but on Home: no window bar is raising this alert.
          h.controller.reportVisibility(foreground: true);
          expect(h.controller.shouldSuppressInForeground(alert), isFalse);
          h.controller.reportVisibility(foreground: true, viewedHostId: 2);
          expect(h.controller.shouldSuppressInForeground(alert), isTrue);
          const otherSession = PushNavigationTarget(
            hostId: 2,
            kind: PushEventKind.alert,
            sessionName: 'other',
            windowId: '@5',
          );
          expect(
            h.controller.shouldSuppressInForeground(otherSession),
            isFalse,
          );
        },
      );

      test('a secure storage failure leaves settings usable', () async {
        final failing = _ThrowingSecretStore();
        final harness = _Harness();
        addTearDown(harness.dispose);
        await harness.settings.setBool(
          'push_notifications_enabled',
          value: true,
        );
        final container = ProviderContainer(
          overrides: [
            pushNotificationsAvailableProvider.overrideWithValue(true),
            pushMessagingGatewayProvider.overrideWithValue(harness.gateway),
            pushDeviceStoreProvider.overrideWithValue(
              PushDeviceStore(secrets: failing),
            ),
            settingsServiceProvider.overrideWithValue(harness.settings),
            diagnosticsLoggerProvider.overrideWithValue(harness.logger),
            pushHostLinksProvider.overrideWithValue(() => const []),
            pushHostIdsProvider.overrideWithValue(() async => [1]),
            pushHostSettingsProvider.overrideWithValue(() async => {}),
            pushHostChangesProvider.overrideWithValue(Stream<void>.empty),
            pushHostPushWriterProvider.overrideWithValue(
              (_, {required enabled}) async {},
            ),
            pushTerminalNotificationsEnabledProvider.overrideWithValue(
              () => true,
            ),
            pushLocalBridgesProvider.overrideWithValue((_) => const []),
            pushNotificationContextStoreProvider.overrideWithValue(
              _MemoryContextStore(),
            ),
            pushHostLabelsProvider.overrideWithValue(() async => {}),
            pushNotificationChannelInstallerProvider.overrideWithValue(
              () async {},
            ),
          ],
        );
        addTearDown(container.dispose);
        container.read(pushNotificationControllerProvider);
        await pumpEventQueue();
        final state = container.read(pushNotificationControllerProvider);
        expect(state.loaded, isTrue);
        expect(state.enabled, isFalse);
        final target = await container
            .read(pushNotificationControllerProvider.notifier)
            .resolve(const PushRemoteMessage(data: {'v': '1', 'p': 'AAAA'}));
        expect(target, isNull);
      });

      test('a helper that lacked push is asked again later', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1)..unsupported = true;
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        link
          ..unsupported = false
          ..commands.clear();
        await h.controller.syncNow();
        expect(link.commands, isEmpty);
        h.now = h.now.add(pushUnsupportedRetryInterval);
        await h.controller.syncNow();
        expect(link.types, contains('push_register'));
      });

      test('send test tells apart no hosts and hosts turned off', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        await h.start();
        await h.controller.enable();
        expect(await h.controller.sendTest(), PushTestOutcome.noConnectedHost);
        h.links.add(link);
        await h.controller.setHostEnabled(1, enabled: false);
        expect(await h.controller.sendTest(), PushTestOutcome.noEnabledHost);
      });
    });

    group('review round 2', () {
      Map<String, Object?> lastPresence(_FakeLink link) =>
          link.commands.lastWhere(
                (command) => command['type'] == 'push_presence',
              )['push']!
              as Map<String, Object?>;

      test('background presence claims only what the app will raise', () async {
        final mounted = _FakeLink(connectionId: 10, hostId: 1);
        final unmounted = _FakeLink(connectionId: 11, hostId: 2);
        h.links.addAll([mounted, unmounted]);
        h.alertListeners.add(10);
        h.bridgesByHost[2] = ['0123456789abcdef0123456789abcdef'];
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: false);
        await pumpEventQueue();
        await h.controller.syncNow();

        expect(lastPresence(mounted)['local'], isTrue);
        expect(lastPresence(mounted)['alerts'], isTrue);
        expect(lastPresence(mounted)['bridges'], isEmpty);
        expect(lastPresence(unmounted)['local'], isTrue);
        expect(lastPresence(unmounted)['alerts'], isFalse);
        expect(lastPresence(unmounted)['bridges'], [
          '0123456789abcdef0123456789abcdef',
        ]);

        // A connection with neither is idle, said once.
        h.alertListeners.clear();
        h.bridgesByHost.clear();
        await h.controller.syncNow();
        expect(lastPresence(mounted)['local'], isFalse);
        mounted.commands.clear();
        await h.controller.syncNow();
        expect(mounted.commands, isEmpty);
      });

      test('a backgrounded iOS app reports idle', () async {
        h.localPresenceSupported = false;
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.alertListeners.add(10);
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: false);
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(lastPresence(link)['local'], isFalse);
      });

      test(
        'an opt-in that never got an FID does not schedule an unregistration',
        () async {
          for (final setup in <void Function(_FakeGateway)>[
            (gateway) => gateway.permission = false,
            (gateway) => gateway.fid = null,
          ]) {
            final harness = _Harness();
            addTearDown(harness.dispose);
            setup(harness.gateway);
            await harness.start();
            await harness.controller.enable();
            expect(
              harness.gateway.calls,
              isNot(contains('deleteInstallation')),
            );
            expect(
              await harness.settings.getBool(
                'push_notifications_token_delete_pending',
              ),
              isFalse,
            );
          }
        },
      );

      test(
        'an opt-in finishes a pending installation deletion before registering',
        () async {
          final gate = Completer<void>();
          final gateway = _GatedRegisterGateway(gate);
          final harness = _Harness(gateway: gateway);
          addTearDown(harness.dispose);
          await harness.settings.setBool(
            'push_notifications_token_delete_pending',
            value: true,
          );
          // The retry at start fails, so the deletion is still pending.
          gateway.deleteError = Exception('offline');
          await harness.start();
          gateway
            ..deleteError = null
            ..calls.clear();
          final enabling = harness.controller.enable();
          await pumpEventQueue();
          expect(gateway.calls, contains('register'));
          // A heartbeat during the opt-in must not delete the new registration.
          harness.now = harness.now.add(pushRegistrationRetryMax);
          await harness.controller.syncNow();
          await pumpEventQueue();
          gate.complete();
          await enabling;
          await harness.controller.syncNow();
          await pumpEventQueue();
          expect(
            gateway.calls.where((call) => call == 'deleteInstallation'),
            hasLength(1),
          );
          expect(
            gateway.calls.indexOf('deleteInstallation'),
            lessThan(gateway.calls.indexOf('registerInstallation')),
          );
          expect(
            await harness.settings.getBool(
              'push_notifications_token_delete_pending',
            ),
            isFalse,
          );
          expect(harness.state.enabled, isTrue);
        },
      );

      test(
        'an opt-in that cannot delete the old installation fails and keeps the '
        'deletion pending',
        () async {
          await h.settings.setBool(
            'push_notifications_token_delete_pending',
            value: true,
          );
          h.gateway.deleteError = Exception('offline');
          await h.start();
          h.gateway.calls.clear();

          expect(
            await h.controller.enable(),
            PushSetupFailure.tokenUnavailable,
          );
          // The old FID is never registered again under a new device key, and
          // the failed opt-in keeps trying to delete it rather than unregister.
          expect(h.gateway.calls, isNot(contains('registerInstallation')));
          expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
          expect(h.gateway.registrations, isEmpty);
          expect(h.state.enabled, isFalse);
          expect(
            await h.settings.getBool('push_notifications_token_delete_pending'),
            isTrue,
          );
        },
      );

      test(
        'an opt-in after the keys were lost deletes the old installation first',
        () async {
          await h.start();
          await h.controller.enable();
          // The keys are gone at the next start, but hosts may still hold
          // tickets for the FID.
          h.secrets.values.clear();
          await h.restart();
          expect(h.state.enabled, isFalse);
          h.gateway
            ..registerError = const PushSetupException(
              PushSetupFailure.appCheckFailed,
            )
            ..calls.clear();

          expect(await h.controller.enable(), PushSetupFailure.appCheckFailed);
          expect(
            h.gateway.calls,
            containsAllInOrder(['deleteInstallation', 'registerInstallation']),
          );

          // The retired FID needs no second deletion.
          h.gateway
            ..registerError = null
            ..calls.clear();
          expect(await h.controller.enable(), isNull);
          expect(h.gateway.calls, isNot(contains('deleteInstallation')));
        },
      );

      test(
        'a dead FID is not sealed again when FCM cannot unregister it',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..registerResult = 'token_unregistered';
          h.links.add(link);
          await h.start();
          h.gateway.unregisterError = Exception('offline');
          await h.controller.enable();
          final registrations = h.gateway.registrations.length;
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(registrations));
        },
      );

      test('ticket renewal retries back off', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        h.gateway
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          )
          ..fid = 'fid-rotated'
          ..registered.add('fid-rotated');
        await pumpEventQueue();
        int attempts() => h.gateway.registrations
            .where((entry) => entry['fid'] == 'fid-rotated')
            .length;
        expect(attempts(), 1);
        Future<void> after(Duration delay) async {
          h.now = h.now.add(delay);
          await h.controller.syncNow();
          await pumpEventQueue();
        }

        await after(pushRegistrationRetryInterval);
        expect(attempts(), 2);
        // The next wait is twice as long.
        await after(pushRegistrationRetryInterval);
        expect(attempts(), 2);
        await after(pushRegistrationRetryInterval);
        expect(attempts(), 3);
      });

      test('a reconnected terminal still counts as viewed', () async {
        final link = _FakeLink(connectionId: 12, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        // The route still names the connection from before the reconnect.
        h.controller.reportVisibility(
          foreground: true,
          viewedHostId: 1,
          viewedConnectionId: 7,
        );
        await h.controller.syncNow();
        expect(lastPresence(link)['foreground'], isTrue);
      });

      test('deleted hosts are dropped from the bookkeeping', () async {
        final link = _FakeLink(connectionId: 10, hostId: 3);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(h.state.registeredHostIds, {3});
        await h.controller.setHostEnabled(3, enabled: false);
        expect(h.state.disabledHostIds, {3});

        h.links.clear();
        h.hostIds = () => [1, 2];
        await h.restart();
        expect(h.state.registeredHostIds, isEmpty);
        expect(h.state.disabledHostIds, isEmpty);
        await h.controller.disable();
        expect(
          await h.settings.getString('push_notifications_pending_unregister'),
          '{}',
        );
      });

      test('a short host-reference key is rejected', () async {
        final store = PushDeviceStore(secrets: h.secrets);
        final created = await store.loadOrCreate();
        final raw = jsonDecode(h.secrets.values.values.single) as Map;
        raw['hostRefKey'] = encodePushBase64([1, 2, 3]);
        h.secrets.values[h.secrets.values.keys.single] = jsonEncode(raw);
        expect(await store.load(), isNull);
        final regenerated = await store.loadOrCreate();
        expect(regenerated.hostRefKey, hasLength(32));
        expect(regenerated.hostRefKey, isNot(created.hostRefKey));
      });
    });

    group('review round 2 follow-up', () {
      test('a failed auto-init disable is persisted and retried', () async {
        await h.start();
        await h.controller.enable();
        h.gateway.autoInitError = Exception('plugin');
        await h.controller.disable();
        expect(
          await h.settings.getBool(
            'push_notifications_auto_init_disable_pending',
          ),
          isTrue,
        );
        h.gateway
          ..autoInitError = null
          ..calls.clear();
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.calls, contains('autoInit:false'));
        expect(
          await h.settings.getBool(
            'push_notifications_auto_init_disable_pending',
          ),
          isFalse,
        );
      });

      test('an opt-out interrupted by the app being killed finishes at start', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(h.context.stored, isNotNull);
        // What a kill right after the opt-out began leaves behind.
        await h.settings.setBool('push_notifications_enabled', value: false);
        await h.settings.setBool(
          'push_notifications_opt_out_pending',
          value: true,
        );
        h.links.clear();
        h.gateway.calls.clear();
        await h.restart();

        expect(h.state.enabled, isFalse);
        expect(h.secrets.values, isEmpty);
        // The notification context's copy of the device key goes too.
        expect(h.context.stored, isNull);
        expect(
          h.gateway.calls,
          containsAllInOrder(['autoInit:false', 'deleteInstallation']),
        );
        expect(
          await h.settings.getBool('push_notifications_opt_out_pending'),
          isFalse,
        );
        // The host that held the registration is unregistered when it attaches.
        h.links.add(link);
        link.commands.clear();
        await h.controller.syncNow();
        expect(link.types, ['push_unregister']);
        expect((link.commands.single['push']! as Map)['deviceId'], _deviceId);
      });
    });

    test(
      'an endpoint lost during registration still needs opt-out cleanup',
      () async {
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        final gate = Completer<void>();
        final link = _FakeLink(connectionId: 10, hostId: 1)
          ..registerGate = gate;
        h.links.add(link);
        final pending = h.controller.sendTest();
        await pumpEventQueue();
        h.links.clear();
        gate.complete();
        expect(await pending, PushTestOutcome.noConnectedHost);
        expect(link.types, ['push_register']);
        expect(h.state.registeredHostIds, contains(1));
        await h.controller.disable();
        link.commands.clear();
        h.links.add(link);
        await h.controller.syncNow();
        expect(link.types, ['push_unregister']);
      },
    );

    test('endpoint disappears during the consent lookup', () async {
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      final old = _FakeLink(connectionId: 10, hostId: 1);
      final replacement = _FakeLink(
        connectionId: 10,
        hostId: 1,
        endpoint: (
          jumpHostId: null,
          hostname: 'other.example',
          port: 22,
          username: 'demo',
        ),
      );
      h.options = const AgentAlertOptions(epoch: 'fresh');
      h.links.add(old);
      h.onChoiceRead = () {
        h.onChoiceRead = null;
        h.links
          ..clear()
          ..add(replacement);
      };
      await h.controller.syncNow();
      expect(h.links.single, same(replacement));
      expect(old.types, isNot(contains('push_register')));
      expect(replacement.commands, isEmpty);
    });

    test(
      'endpoint checks reject cached enrollment after a failed read',
      () async {
        final old = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(old);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(old.types, contains('push_register'));

        old.commands.clear();
        final newer = _FakeLink(connectionId: 20, hostId: 1);
        h.links.add(newer);
        h.hostSettingsFail = true;
        h.alertListeners.add(10);
        h.controller.reportVisibility(foreground: false);
        expect(await h.controller.sendTest(), PushTestOutcome.failed);
        expect(old.types, contains('push_presence'));
        expect([
          ...old.types,
          ...newer.types,
        ], isNot(contains('push_register')));
        expect([...old.types, ...newer.types], isNot(contains('push_test')));
        h.hostSettingsFail = false;
        expect(await h.controller.sendTest(), PushTestOutcome.sent);
        expect(newer.types, containsAllInOrder(['push_register', 'push_test']));
      },
    );

    test(
      'endpoint checks require the final queued sync to read settings',
      () async {
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        final gate = Completer<void>();
        final link = _FakeLink(connectionId: 10, hostId: 1)
          ..registerGate = gate;
        h.links.add(link);
        final pending = h.controller.sendTest();
        await pumpEventQueue();
        final registering = link.types.contains('push_register');
        h.hostSettingsFail = true;
        final queued = h.controller.syncNow();
        gate.complete();
        await queued;
        expect(registering, isTrue);
        expect(await pending, PushTestOutcome.failed);
        expect(link.types, isNot(contains('push_test')));
      },
    );

    for (final change in ['unavailable', 'missing', 'off', 'replacement']) {
      test('endpoint checks revalidate $change before a test retry', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        link.commands.clear();
        link.testResults.add('not_registered');
        link.onTest = () {
          link.onTest = null;
          switch (change) {
            case 'unavailable':
              h.hostSettingsFail = true;
            case 'missing':
              h.hostIds = () => [2];
            case 'off':
              h.hostPrefs[1] = const HostNotificationPrefs(
                pushWhenClosed: false,
              );
            case 'replacement':
              h.links
                ..clear()
                ..add(
                  _FakeLink(
                    connectionId: 10,
                    hostId: 1,
                    endpoint: (
                      jumpHostId: null,
                      hostname: 'different.example',
                      port: 22,
                      username: 'demo',
                    ),
                  ),
                );
          }
        };
        expect(await h.controller.sendTest(), PushTestOutcome.failed);
        expect(link.types.where((type) => type == 'push_test'), hasLength(1));
        expect(link.types, isNot(contains('push_register')));
        if (change == 'replacement') expect(h.links.single.commands, isEmpty);
      });
    }

    void useDeviceConsent(TargetPlatform os) {
      TestWidgetsFlutterBinding.ensureInitialized();
      h.nativeConsent = true;
      debugDefaultTargetPlatformOverride = os;
      final m =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? stored;
      m.setMockMethodCallHandler(notificationPrivacyChannel, (c) async {
        if (c.method == 'read') return stored;
        stored = c.method == 'disable' ? null : c.arguments as String;
        return true;
      });
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        m.setMockMethodCallHandler(notificationPrivacyChannel, null);
      });
    }

    test(
      'a gateway edit invalidates only its route, including nested jumps',
      () async {
        useDeviceConsent(TargetPlatform.android);
        final privacy = h.container.read(agentAlertOptionsProvider.notifier);
        await privacy.set(previews: true, quickReply: false);
        final repo = HostRepository(
          h.database,
          SecretEncryptionService.forTesting(),
          alertPreferences: privacy,
        );
        Future<Host> add(String name, [int? jump]) async {
          final id = await repo.insert(
            HostsCompanion.insert(
              label: name,
              hostname: 'one.example',
              username: 'demo',
              jumpHostId: Value(jump),
            ),
          );
          return (await repo.getById(id))!;
        }

        final outer = await add('Gateway');
        final inner = await add('Proxy', outer.id);
        final leaf = await add('Target', inner.id);
        final other = await add('Independent');
        final viaGateway = SshConnectionConfig.fromHost(
          leaf,
          jumpHostConfig: SshConnectionConfig.fromHost(
            inner,
            jumpHostConfig: SshConnectionConfig.fromHost(outer),
          ),
        );
        // SSH kept the configured jump ID but skipped the hop on local Wi-Fi.
        final bypass = SshConnectionConfig.fromHost(leaf);
        final cleared = <int?>[];
        privacy.clearDelivered = (id) async => cleared.add(id);
        await repo.update(outer.copyWith(label: 'Renamed'));
        final original = await repo.getHostNotificationSettings();
        expect(viaGateway.matchesNotificationRoute(leaf.id, original), isTrue);
        expect(bypass.matchesNotificationRoute(leaf.id, original), isTrue);
        expect(cleared, isEmpty);
        await repo.updateFields(
          outer.id,
          const HostsCompanion(port: Value(2222)),
        );
        final changed = await repo.getHostNotificationSettings();
        expect(viaGateway.matchesNotificationRoute(leaf.id, changed), isFalse);
        expect(bypass.matchesNotificationRoute(leaf.id, changed), isTrue);
        expect(cleared, unorderedEquals([outer.id, inner.id, leaf.id]));
        expect(
          h.container.read(agentAlertOptionsProvider).hostEpochs.keys,
          unorderedEquals(cleared),
        );
        await repo.update(leaf.copyWith(jumpHostId: Value(other.id)));
        expect(
          bypass.matchesNotificationRoute(
            leaf.id,
            await repo.getHostNotificationSettings(),
          ),
          isFalse,
        );
      },
    );

    for (final disconnected in [true, false]) {
      test(
        'retry retirement only on the old client, disconnected=$disconnected',
        () async {
          h.useHostDatabase = true;
          final repo = HostRepository(
            h.database,
            SecretEncryptionService.forTesting(),
          );
          final id = await repo.insert(
            HostsCompanion.insert(
              label: 'First',
              hostname: 'one.example',
              username: 'demo',
              remoteMuxBackend: const Value('monkeyMux'),
              pushWhenClosed: const Value(true),
            ),
          );
          final old = _FakeLink(connectionId: 10, hostId: id);
          h.links.add(old);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          old.commands.clear();
          old.failUnregister = true;
          await repo.updateFields(id, const HostsCompanion(port: Value(2222)));
          await h.controller.syncNow();
          expect(old.types, ['push_unregister']);
          if (disconnected) h.links.remove(old);
          final current = _FakeLink(
            connectionId: 20,
            hostId: id,
            endpoint: (
              hostname: 'one.example',
              port: 2222,
              username: 'demo',
              jumpHostId: null,
            ),
          );
          h.links.add(current);
          await h.controller.syncNow();
          expect(current.types, contains('push_register'));
          current.commands.clear();
          old.commands.clear();
          old.failUnregister = false;
          await h.controller.syncNow();
          expect(old.types, disconnected ? isEmpty : ['push_unregister']);
          expect(
            current.types.contains('push_register'),
            !disconnected,
            reason: 'cleanup can reach the same helper through an alias',
          );
          old.commands.clear();
          expect(await h.controller.sendTest(), PushTestOutcome.sent);
          expect(current.types, isNot(contains('push_unregister')));
          expect(old.commands, isEmpty);
          h.expectLogsClean();
        },
      );
    }

    for (final change in [
      'rename',
      'address',
      'port',
      'username',
      'add gateway',
      'switch gateway',
    ]) {
      for (final os in [TargetPlatform.android, TargetPlatform.iOS]) {
        test(
          'retain only live links for the saved endpoint after $change on $os',
          () async {
            useDeviceConsent(os);
            final linkA = _FakeLink(
              connectionId: 10,
              hostId: 1,
              endpoint: (
                hostname: 'one.example',
                port: 22,
                username: 'demo',
                jumpHostId: change == 'switch gateway' ? 2 : null,
              ),
            );
            h.useHostDatabase = true;
            h.links.add(linkA);
            h.hostIds = () => [1];
            await h.database
                .into(h.database.hosts)
                .insert(
                  HostsCompanion.insert(
                    label: 'First',
                    hostname: 'one.example',
                    username: 'demo',
                    remoteMuxBackend: const Value('monkeyMux'),
                    tmuxSessionName: const Value('main'),
                    pushWhenClosed: const Value(true),
                    notifyAgentAttention: const Value(true),
                  ),
                );
            if (change.endsWith('gateway')) {
              for (final label in ['Gateway A', 'Gateway B']) {
                await h.database
                    .into(h.database.hosts)
                    .insert(
                      HostsCompanion.insert(
                        label: label,
                        hostname: 'gateway.example',
                        username: 'demo',
                      ),
                    );
              }
              if (linkA.endpoint.jumpHostId != null) {
                await (h.database.update(h.database.hosts)
                      ..where((row) => row.id.equals(1)))
                    .write(const HostsCompanion(jumpHostId: Value(2)));
              }
            }
            final privacy = h.container.read(
              agentAlertOptionsProvider.notifier,
            );
            final repo = HostRepository(
              h.database,
              SecretEncryptionService.forTesting(),
              alertPreferences: privacy,
            );
            await h.start();
            await h.controller.enable();
            await privacy.set(previews: true, quickReply: false);
            await h.controller.syncNow();
            await pumpEventQueue();
            Iterable<String> grants(_FakeLink link) => link.commands
                .where((c) => c['type'] == 'push_register')
                .map(
                  (c) => (c['push']! as Map<String, Object?>)['questionGrant'],
                )
                .whereType<String>();
            expect(grants(linkA).isNotEmpty, true);
            final prior = grants(linkA).last;
            final registration =
                linkA.commands.lastWhere(
                      (c) => c['type'] == 'push_register',
                    )['push']!
                    as Map<String, Object?>;
            linkA.commands.clear();
            final host = (await repo.getById(1))!;
            final edited = switch (change) {
              'address' => host.copyWith(hostname: 'two.example'),
              'port' => host.copyWith(port: 2222),
              'username' => host.copyWith(username: 'other'),
              'add gateway' ||
              'switch gateway' => host.copyWith(jumpHostId: const Value(3)),
              _ => host.copyWith(label: 'Renamed'),
            };
            expect(await repo.update(edited), true);
            await pumpEventQueue();
            await h.controller.syncNow();
            final newGrantOnOld = grants(linkA).any((v) => v != prior);
            final removals = linkA.commands.where(
              (c) => c['type'] == 'push_unregister',
            );
            expect(removals.length, change == 'rename' ? 0 : 1);
            if (change != 'rename') {
              final scope = removals.single['push']! as Map<String, Object?>;
              expect(scope.keys, unorderedEquals(['deviceId', 'hostRef']));
              expect(
                scope['deviceId'] == registration['deviceId'] &&
                    scope['hostRef'] == registration['hostRef'],
                isTrue,
              );
              final consent = await privacy.read(1);
              expect(
                consent.grant(
                      scope['deviceId']! as String,
                      scope['hostRef']! as String,
                      'main',
                    ) ==
                    prior,
                isFalse,
              );
              expect(linkA.types, isNot(contains('push_register')));
              expect(linkA.types, isNot(contains('push_presence')));
            }
            final linkB = _FakeLink(
              connectionId: 20,
              hostId: 1,
              endpoint: (
                jumpHostId: edited.jumpHostId,
                hostname: edited.hostname,
                port: edited.port,
                username: edited.username,
              ),
            );
            h.links.add(linkB);
            await h.controller.syncNow();
            final next = grants(linkB);
            expect(linkB.types, isNot(contains('push_unregister')));
            for (final link in [linkA, linkB]) {
              expect(jsonEncode(link.commands).contains('.example'), isFalse);
            }
            h.expectLogsClean();
            expect(
              next.isNotEmpty,
              true,
              reason: 'Valid reconnect still enrolls',
            );
            expect(
              next.last == prior,
              change == 'rename',
              reason: 'rotate only if identity changed',
            );
            h.links.remove(linkB);
            await h.controller.syncNow();
            if (change != 'rename') {
              expect(
                grants(linkA).isEmpty,
                isTrue,
                reason: 'do not fall back to an older open connection',
              );
              expect(await h.controller.sendTest(), PushTestOutcome.failed);
              expect(linkA.types, isNot(contains('push_test')));
            }
            expect(
              newGrantOnOld,
              false,
              reason:
                  'Old live SSH link must not receive a newly rotated grant',
            );
          },
        );
      }
    }

    group('messages', () {
      Future<PushRemoteMessage> sealedMessage({
        required int hostId,
        required String kind,
        String window = '@4',
        String session = 'main',
        String? bridgeId,
        String? acpSessionRef,
      }) async {
        final stored = (await PushDeviceStore(secrets: h.secrets).load())!;
        final hostRef = await derivePushHostRef(
          hostRefKey: stored.hostRefKey,
          hostId: hostId,
        );
        final payload = await sealPushPayloadForTesting(
          devicePublicKey: stored.keyPair.publicKey,
          plaintext: utf8.encode(
            jsonEncode({
              'v': 1,
              'hostRef': hostRef,
              'window': window,
              'bridgeId': ?bridgeId,
              'acpSessionRef': ?acpSessionRef,
              'sessionId': session,
              'kind': kind,
              'ts': 1760000000,
            }),
          ),
          ephemeralSeed: List<int>.generate(32, (index) => index + 1),
          nonce: List<int>.filled(12, 9),
        );
        return PushRemoteMessage(data: {'v': '1', 'p': payload});
      }

      for (final which in [
        'correct',
        'same-destination',
        'obsolete',
        'obsolete-only',
        'obsolete-late',
        'same-destination-late',
      ]) {
        for (final kind in ['input', 'alert', 'finished']) {
          test('endpoint visibility $which $kind', () async {
            final first = _FakeLink(
              connectionId: 20,
              hostId: 2,
              activeWindowId: '@4',
              endpoint: (
                jumpHostId: null,
                hostname: which.startsWith('obsolete')
                    ? 'old.example'
                    : 'one.example',
                port: 22,
                username: 'demo',
              ),
            );
            final current = _FakeLink(
              connectionId: 10,
              hostId: 2,
              activeWindowId: '@4',
            );
            h.links.addAll([
              if (which != 'obsolete-only') current,
              if (!which.endsWith('-late')) first,
            ]);
            await h.start();
            await h.controller.enable();
            final msg = await sealedMessage(hostId: 2, kind: kind);
            final target = await h.controller.resolve(msg);
            expect(target, isNotNull);
            if (which.endsWith('-late')) h.links.add(first);
            expect(
              target!.connectionId,
              which == 'obsolete-only' ? null : 10,
              reason: 'resolved link',
            );
            h.controller.reportVisibility(
              foreground: true,
              viewedHostId: 2,
              viewedConnectionId: which == 'correct' ? 10 : 20,
            );
            await h.controller.syncNow();
            expect(
              h.controller.shouldSuppressInForeground(target),
              !which.startsWith('obsolete'),
              reason: 'An obsolete saved host must not count as seeing the new destination',
            );
            h.expectLogsClean();
          });
        }
      }
      test('a stale endpoint cannot win enrollment or tap routing', () async {
        final obsolete = _FakeLink(
          connectionId: 20,
          hostId: 2,
          endpoint: (
            jumpHostId: null,
            hostname: 'old.example',
            port: 22,
            username: 'demo',
          ),
        );
        final current = _FakeLink(connectionId: 10, hostId: 2);
        h.links.addAll([obsolete, current]);
        await h.start();
        await h.controller.enable();
        expect(await h.controller.sendTest(), PushTestOutcome.sent);
        expect(obsolete.commands, isEmpty);
        expect(
          current.types,
          containsAllInOrder(['push_register', 'push_test']),
        );
        final message = await sealedMessage(hostId: 2, kind: 'input');
        expect((await h.controller.resolve(message))?.connectionId, 10);
        h.links.remove(current);
        expect((await h.controller.resolve(message))?.connectionId, isNull);
        expect(await h.controller.sendTest(), PushTestOutcome.failed);
        expect(obsolete.commands, isEmpty);
      });

      for (final os in [TargetPlatform.android, TargetPlatform.iOS]) {
        for (final previews in [false, true]) {
          test(
            'context recovery restores unrelated decryption without a refresh on $os, previews = $previews',
            () async {
              TestWidgetsFlutterBinding.ensureInitialized();
              debugDefaultTargetPlatformOverride = os;
              final messenger =
                  TestDefaultBinaryMessengerBinding
                      .instance
                      .defaultBinaryMessenger
                    ..setMockMethodCallHandler(notificationPrivacyChannel, (
                      call,
                    ) async {
                      if (call.method == 'write') {
                        h.options = AgentAlertOptions.decode(
                          call.arguments as String,
                        );
                      }
                      return true;
                    });
              addTearDown(() {
                messenger.setMockMethodCallHandler(
                  notificationPrivacyChannel,
                  null,
                );
                debugDefaultTargetPlatformOverride = null;
              });
              h
                ..useHostDatabase = true
                ..hostIds = () => [1, 2];
              if (previews) {
                h.options = const AgentAlertOptions(
                  epoch: 'aaaaaaaa-2222-4333-8444-555555555555',
                );
              }
              final privacy = h.container.read(
                agentAlertOptionsProvider.notifier,
              );
              final repo = HostRepository(
                h.database,
                SecretEncryptionService.forTesting(),
                alertPreferences: privacy,
              );
              for (final label in ['First', 'Other']) {
                await repo.insert(
                  HostsCompanion.insert(
                    label: label,
                    hostname: 'one.example',
                    username: 'demo',
                    remoteMuxBackend: const Value('monkeyMux'),
                    tmuxSessionName: const Value('main'),
                  ),
                );
              }
              h.links.addAll([
                _FakeLink(connectionId: 1, hostId: 1),
                _FakeLink(connectionId: 2, hostId: 2),
              ]);
              await h.start();
              await h.controller.enable();
              await h.controller.syncNow();
              final before = h.context.stored;
              final push = await sealedMessage(hostId: 2, kind: 'input');
              final original = (await repo.getById(1))!;
              h.readFailure = 'locked';
              await repo.update(original.copyWith(hostname: 'new.example'));
              expect(h.context.stored, isNull);
              h.readFailure = null;
              h.hostChanges.add(null);
              await pumpEventQueue();
              h.links.add(
                _FakeLink(
                  connectionId: 3,
                  hostId: 1,
                  endpoint: (
                    jumpHostId: null,
                    hostname: 'new.example',
                    port: 22,
                    username: 'demo',
                  ),
                ),
              );
              await h.controller.syncNow();
              expect(h.context.stored == before, isTrue);
              final context = PushNotificationContext.decode(h.context.stored)!;
              expect(context.deviceId != null, previews);
              final recipient = await pushDeviceKeyPairFromSeed(context.seed);
              final data = await openPushPayload(
                device: recipient,
                payload: push.encryptedPayload!,
              );
              expect(
                data != null &&
                    context.hostIds[PushEvent.tryParse(data)?.hostRef] == 2,
                isTrue,
              );
              final writes = h.context.writes;
              await h.controller.syncNow();
              expect(h.context.writes, writes);
            },
          );
        }
      }

      test('a tap resolves to the host, session and window', () async {
        final link = _FakeLink(connectionId: 10, hostId: 2);
        h.links.add(link);
        await h.start();
        await h.controller.enable();

        final target = await h.controller.resolve(
          await sealedMessage(
            hostId: 2,
            kind: 'permission',
            bridgeId: '0123456789abcdef0123456789abcdef',
            acpSessionRef: '6b6e7f77762ce8de76562a75489f17bae1a9d6912ed777162e2b413884d75f66',
          ),
        );
        expect(
          target,
          PushNavigationTarget(
            hostId: 2,
            kind: PushEventKind.permission,
            route: NotificationRoute.saved(2, {
              2: (
                endpoint: link.endpoint,
                sessionName: 'main',
                prefs: const HostNotificationPrefs(),
              ),
            }),
            sessionName: 'main',
            windowId: '@4',
            bridgeId: '0123456789abcdef0123456789abcdef',
            acpSessionRef: '6b6e7f77762ce8de76562a75489f17bae1a9d6912ed777162e2b413884d75f66',
            connectionId: 10,
          ),
        );
      });

      test(
        'unknown hosts, foreign payloads and a deleted key resolve to null',
        () async {
          await h.start();
          await h.controller.enable();
          expect(
            await h.controller.resolve(
              await sealedMessage(hostId: 99, kind: 'alert'),
            ),
            isNull,
          );
          expect(
            await h.controller.resolve(
              const PushRemoteMessage(data: {'v': '1', 'p': 'AAAA'}),
            ),
            isNull,
          );
          expect(
            await h.controller.resolve(const PushRemoteMessage(data: {})),
            isNull,
          );

          final message = await sealedMessage(hostId: 1, kind: 'finished');
          await h.controller.disable();
          expect(await h.controller.resolve(message), isNull);
        },
      );

      test('foreground pushes for the window on screen are dropped', () async {
        final link = _FakeLink(
          connectionId: 10,
          hostId: 2,
          activeWindowId: '@4',
        );
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: true, viewedHostId: 2);

        const onScreen = PushNavigationTarget(
          hostId: 2,
          kind: PushEventKind.permission,
          sessionName: 'main',
          windowId: '@4',
        );
        expect(h.controller.shouldSuppressInForeground(onScreen), isTrue);
        const otherWindow = PushNavigationTarget(
          hostId: 2,
          kind: PushEventKind.permission,
          sessionName: 'main',
          windowId: '@5',
        );
        expect(h.controller.shouldSuppressInForeground(otherWindow), isFalse);
        // The window bar already alerts for a live connection.
        const alert = PushNavigationTarget(
          hostId: 2,
          kind: PushEventKind.alert,
          sessionName: 'main',
          windowId: '@5',
        );
        expect(h.controller.shouldSuppressInForeground(alert), isTrue);
        const otherHost = PushNavigationTarget(
          hostId: 3,
          kind: PushEventKind.alert,
          sessionName: 'main',
          windowId: '@5',
        );
        expect(h.controller.shouldSuppressInForeground(otherHost), isFalse);
        const test = PushNavigationTarget(hostId: 2, kind: PushEventKind.test);
        expect(h.controller.shouldSuppressInForeground(test), isFalse);
      });
    });
  });
}
