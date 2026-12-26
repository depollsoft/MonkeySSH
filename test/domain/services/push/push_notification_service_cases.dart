import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel, appFlavor;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/app_metadata.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_crypto.dart';
import 'package:monkeyssh/domain/services/push/push_device_store.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_context.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/push/push_registration_outcome.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/telemetry_service.dart';

import '../../../helpers/recording_diagnostics_logger.dart';
import '../../../helpers/telemetry_test_fakes.dart';

/// The slow heartbeat waits for the next whole minute. On this clock that is
/// exactly [pushPresenceSlowHeartbeatInterval] away.
final _onTheMinute = Clock.fixed(DateTime.utc(2026, 12, 1, 12));

const _fid = 'cTestFidThatMustNeverBeLogged';
const _ticket = 'v1.k1.sealed-ticket-that-must-never-be-logged';
const _deviceId = 'pX7cQe2LrV0sNw4yJk9aTg';

class _FakeGateway implements PushMessagingGateway {
  bool permission = true;
  String? fid = _fid;
  Exception? installationError;
  Exception? registerError;
  Exception? unregisterError;
  Exception? deleteError;
  Completer<void>? registrationGate;
  Completer<void>? ticketGate;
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
  Future<bool> hasPermission() async {
    calls.add('hasPermission');
    return permission;
  }

  @override
  Future<String?> registerInstallation() async {
    calls.add('registerInstallation');
    await registrationGate?.future;
    if (installationError case final error?) throw error;
    return fid;
  }

  @override
  Future<void> unregisterInstallation({bool forRepair = false}) async {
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
    String? liveActivityToken,
  }) async {
    calls.add('register');
    appNotificationFlags.add(appNotifications);
    registrations.add({
      'fid': fid,
      'platform': platform,
      'deviceId': deviceId,
      'liveActivityToken': ?liveActivityToken,
    });
    await ticketGate?.future;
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

class _ThrowingSecretStore implements PushSecretStore {
  @override
  Future<void> delete(String key) async {}

  @override
  Future<String?> read(String key) async =>
      throw Exception('keychain unavailable');

  @override
  Future<void> write(String key, String value) async {}
}

class _MockHostRepository extends Mock implements HostRepository {}

class _MockKeyRepository extends Mock implements KeyRepository {}

class _MockKnownHostsRepository extends Mock implements KnownHostsRepository {}

class _MockSshClient extends Mock implements SSHClient {}

class _RecordingMonkeyMuxService extends Mock implements MonkeyMuxService {
  final calls = <({int connectionId, String sessionName, String type})>[];

  @override
  Future<MonkeyMuxPushControlResult> runPushControl(
    SshSession session,
    String sessionName,
    Map<String, Object?> command, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async {
    calls.add((
      connectionId: session.connectionId,
      sessionName: sessionName,
      type: command['type']! as String,
    ));
    return const MonkeyMuxPushControlResult(ok: true);
  }
}

class _FakePushSshService extends SshService {
  _FakePushSshService({
    required super.hostRepository,
    required super.keyRepository,
    required super.knownHostsRepository,
  });

  final Map<int, SshSession> _sessions = {};
  int _nextId = 1;

  @override
  Map<int, SshSession> get sessions => Map.unmodifiable(_sessions);

  @override
  Iterable<SshSession> get allSessions => _sessions.values;

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    final connectionId = _nextId++;
    final client = _MockSshClient();
    final done = Completer<void>();
    when(() => client.done).thenAnswer((_) => done.future);
    when(() => client.isClosed).thenReturn(false);
    when(client.close).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    when(client.disconnect).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    _sessions[connectionId] = SshSession(
      connectionId: connectionId,
      hostId: hostId,
      client: client,
      config: SshConnectionConfig(
        hostname: 'host-$hostId.example.com',
        port: 22,
        username: 'tester',
      ),
    );
    return SshConnectionResult(success: true, connectionId: connectionId);
  }

  @override
  Future<void> disconnect(int connectionId) async {
    final session = _sessions.remove(connectionId);
    await session?.close();
  }

  @override
  Future<void> disconnectAll() async {
    final active = _sessions.values.toList(growable: false);
    _sessions.clear();
    for (final session in active) {
      await session.close();
    }
  }
}

class _FakeLink implements PushHostLink {
  _FakeLink({
    required this.connectionId,
    required this.hostId,
    this.activeWindowId,
    this.sessionName = 'main',
  });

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
  bool presenceFails = false;

  /// The heartbeat the helper accepts on push_presence (0.1.337+).
  int? heartbeatSeconds;
  String testResult = 'sent';
  void Function()? onTest;
  Completer<void>? testGate;
  Completer<void>? retryGate;
  bool legacyTest = false;
  bool omitReplyTarget = false;
  String? registeredTarget;
  String? wrongTarget;
  String? wrongRegistration;

  /// Answers to the next targeted tests, before [testResult].
  final testResults = <String>[];
  String? registerResult;
  Completer<void>? registerGate;

  /// Whether the helper applies registration events (0.1.233+) and echoes
  /// them on push_registered.
  bool filtersEvents = true;
  bool supportsMute = false;
  bool loseRegisterReply = false;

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
      if (presenceFails) return const MonkeyMuxPushControlResult(ok: false);
    }
    if (unsupported) {
      // As runPushControl: an unregister an older helper refused only fails.
      return MonkeyMuxPushControlResult(
        ok: false,
        unsupported: command['type'] != 'push_unregister',
      );
    }
    final replyTarget = omitReplyTarget
        ? null
        : wrongTarget ?? registeredTarget;
    if (command['type'] == 'push_test_targeted') {
      onTest?.call();
      if (legacyTest) {
        return const MonkeyMuxPushControlResult(ok: false, unsupported: true);
      }
      await testGate?.future;
      if (testResults.isEmpty) await retryGate?.future;
    }
    if (command['type'] == 'push_unregister' && failUnregister) {
      return const MonkeyMuxPushControlResult(ok: false);
    }
    if (command['type'] == 'push_register') {
      await registerGate?.future;
      if (loseRegisterReply) throw StateError('registration reply lost');
      final result = registerResult;
      if (result != null) {
        registerResult = null;
        return MonkeyMuxPushControlResult(ok: true, result: result);
      }
      final push = command['push']! as Map<String, Object?>;
      String digest(String value) =>
          crypto.sha256.convert(utf8.encode(value)).toString().substring(0, 32);
      final hash = digest(push['ticket']! as String);
      registeredTarget = digest(
        'push-test-v1\n$sessionName\n${push['deviceId']}\n${push['hostRef']}\n$hash',
      );
      return MonkeyMuxPushControlResult(
        ok: true,
        result: 'registered',
        testTarget: legacyTest ? null : wrongRegistration ?? registeredTarget,
        events: filtersEvents
            ? ((supportsMute ? push['resumeEvents'] : null) ?? push['events'])!
                  as List<String>
            : null,
      );
    }
    return MonkeyMuxPushControlResult(
      ok: true,
      heartbeatSeconds: command['type'] == 'push_presence'
          ? heartbeatSeconds
          : null,
      testTarget: command['type'] == 'push_test_targeted' ? replyTarget : null,
      result: command['type'] == 'push_test_targeted'
          ? (testResults.isEmpty ? testResult : testResults.removeAt(0))
          : null,
    );
  }
}

class _MemoryContextStore implements PushNotificationContextStore {
  String? stored;
  int writes = 0;
  Completer<void>? writeGate;

  @override
  Future<void> write(String encoded) async {
    await writeGate?.future;
    stored = encoded;
    writes++;
  }

  @override
  Future<String?> read() async => stored;

  @override
  Future<void> delete() async => stored = null;
}

class _PushSettings extends SettingsService {
  _PushSettings(super.database);

  final awaitingHostsWrite = Completer<void>();
  Completer<void>? awaitingHostsGate;

  @override
  Future<void> setString(String key, String value) async {
    if (key == SettingKeys.pushAwaitingHosts && awaitingHostsGate != null) {
      final gate = awaitingHostsGate!;
      awaitingHostsGate = null;
      awaitingHostsWrite.complete();
      await gate.future;
    }
    await super.setString(key, value);
  }
}

class _Harness {
  _Harness() {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    settings = _PushSettings(database);
  }

  late final AppDatabase database;
  late final _PushSettings settings;
  final gateway = _FakeGateway();
  final secrets = _MemorySecretStore();
  final logger = RecordingDiagnosticsLogger();
  final analytics = FakeTelemetryAnalyticsClient();
  late final telemetry = TelemetryService(
    status: TelemetryServiceStatus.ready,
    collectionEnabled: false,
    diagnosticsLogger: logger,
    analyticsClient: analytics,
    crashReporter: FakeTelemetryCrashReporter(),
  );
  final links = <_FakeLink>[];
  DateTime now = DateTime.utc(2026, 10, 9, 12);
  List<int> Function() hostIds = () => [1, 2, 3];

  /// Configured MonkeyMux session per saved host; absent means none.
  final hostSessions = <int, String?>{};

  /// Notification preferences per saved host; absent means all on.
  final hostPrefs = <int, HostNotificationPrefs>{};

  /// Makes reading the hosts' settings fail while set.
  bool hostSettingsFail = false;
  int hostSettingsReads = 0;
  int linkReads = 0;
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
      pushNotificationsAvailableProvider.overrideWithValue(true),
      pushMessagingGatewayProvider.overrideWithValue(gateway),
      pushDeviceStoreProvider.overrideWithValue(
        PushDeviceStore(secrets: secrets),
      ),
      settingsServiceProvider.overrideWithValue(settings),
      diagnosticsLoggerProvider.overrideWithValue(logger),
      telemetryServiceProvider.overrideWithValue(telemetry),
      pushHostLinksProvider.overrideWithValue(() {
        linkReads++;
        return List.of(links);
      }),
      pushHostIdsProvider.overrideWithValue(() async => hostIds()),
      pushHostSettingsProvider.overrideWithValue(() async {
        hostSettingsReads++;
        return {
          if (hostSettingsFail) ...throw StateError('hosts unreadable'),
          for (final id in hostIds())
            id: (
              sessionName: hostSessions[id],
              prefs: hostPrefs[id] ?? const HostNotificationPrefs(),
            ),
        };
      }),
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

    test('nothing contacts FCM or hosts before opt-in', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      await h.start();
      await h.editHost(
        1,
        const HostNotificationPrefs()
            .withPreset(HostNotificationPreset.attention)
            .withMuteUntil(h.now.add(const Duration(hours: 1))),
      );
      await h.controller.syncNow();
      await h.editHost(1, h.hostPrefs[1]!.withMuteUntil(null));
      h.controller.reportVisibility(foreground: true, viewedHostId: 1);
      await pumpEventQueue();

      expect(h.state.loaded, isTrue);
      expect(h.state.enabled, isFalse);
      expect(await hasPushNotificationChoice(h.settings), isFalse);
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
      'ten minutes without links runs no heartbeat or host queries',
      () async {
        await h.start();
        expect(await h.controller.enable(), isNull);
        await h.controller.syncNow();
        expect(h.state.enabled, isTrue);

        fakeAsync((async) {
          h.hostSettingsReads = 0;
          // Re-evaluate the timer inside the fake clock, and run an explicit
          // sync to exercise the empty-link query path too.
          h.controller.reportVisibility(foreground: false);
          async.flushMicrotasks();
          final reads = h.linkReads;
          async.elapse(const Duration(minutes: 10));
          expect(h.linkReads, reads);
          expect(h.hostSettingsReads, 0);
        });

        final link = _FakeLink(connectionId: 10, hostId: 2);
        h.links.add(link);
        await h.controller.syncNow();
        expect(h.state.linkedHostIds, contains(2));
        expect(h.hostSettingsReads, greaterThan(0));
        h.links.clear();
        await h.controller.syncNow();
        expect(h.state.linkedHostIds, isEmpty);
      },
    );

    test('the heartbeat slows once every reporting host accepts it', () async {
      final link = _FakeLink(connectionId: 10, hostId: 2)
        ..heartbeatSeconds = pushPresenceSlowHeartbeatLimit.inSeconds;
      h.links.add(link);
      await h.start();
      final short = <Timer>[];
      final long = <Timer>[];
      await runZoned(
        () => withClock(_onTheMinute, () async {
          expect(await h.controller.enable(), isNull);
          h.controller.reportVisibility(foreground: true, viewedHostId: 2);
          await h.controller.syncNow();
          expect(short.where((timer) => timer.isActive), isEmpty);
          expect(long.last.isActive, isTrue);
          expect(
            (link.commands.last['push']! as Map)['heartbeatSeconds'],
            pushPresenceSlowHeartbeatLimit.inSeconds,
          );

          // A host that still counts 45 seconds as stale needs the short one.
          link.heartbeatSeconds = null;
          await h.controller.syncNow();
          expect(short.last.isActive, isTrue);
          expect(long.last.isActive, isFalse);
        }),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == pushPresenceHeartbeatInterval) short.add(timer);
            if (duration == pushPresenceSlowHeartbeatInterval) long.add(timer);
            return timer;
          },
        ),
      );
      h.controller.reportVisibility(foreground: false);
    });

    test(
      'declined permission leaves no FCM registration, key or ticket',
      () async {
        h.gateway.permission = false;
        await h.start();

        expect(await h.controller.enable(), PushSetupFailure.permissionDenied);

        expect(h.state.enabled, isFalse);
        expect(h.state.failure, PushSetupFailure.permissionDenied);
        expect(await hasPushNotificationChoice(h.settings), isTrue);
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

        // No navigation or host changes after the failed opt-in. Only the
        // periodic sync can finish cleanup while the app stays open.
        void Function()? tick;
        Timer? heartbeat;
        final failure = await runZoned(
          () => withClock(_onTheMinute, h.controller.enable),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              final timer = parent.createTimer(zone, duration, callback);
              if (duration == pushPresenceSlowHeartbeatInterval) {
                heartbeat = timer;
                tick = () {
                  if (timer.isActive) callback();
                };
              }
              return timer;
            },
          ),
        );
        expect(failure, PushSetupFailure.appCheckFailed);
        expect(
          await h.settings.getBool('push_notifications_token_delete_pending'),
          isTrue,
        );

        h.gateway.calls.clear();
        h.now = h.now.add(pushRegistrationRetryInterval);
        tick?.call();
        await pumpEventQueue();
        expect(h.gateway.calls, ['autoInit:false', 'deleteInstallation']);
        tick?.call();
        await pumpEventQueue();
        expect(heartbeat?.isActive, isFalse);
      },
    );

    test(
      'Android reports only coarse opted-in registration outcomes',
      () async {
        await h.start();
        h.gateway.registerError = const PushSetupException(
          PushSetupFailure.appCheckFailed,
          outcome: PushRegistrationOutcome.appCheckForbidden,
        );
        expect(await h.controller.enable(), PushSetupFailure.appCheckFailed);
        expect(h.analytics.events, isEmpty);

        await h.telemetry.setCollectionEnabled(enabled: true);
        expect(await h.controller.enable(), PushSetupFailure.appCheckFailed);
        final event = h.analytics.events.single;
        expect(event.name, 'android_push_registration');
        expect(event.parameters, {
          'phase': 'opt_in',
          'outcome': 'app_check_forbidden',
          'flavor': const {'private', 'production'}.contains(appFlavor)
              ? appFlavor
              : 'unknown',
          'preview_build': isPreviewBuild ? 1 : 0,
          'provider': 'debug',
        });

        h.gateway.registerError = null;
        expect(await h.controller.enable(), isNull);
        h.gateway
          ..registerError = Exception('$_fid $_ticket $_deviceId')
          ..fid = 'rotated'
          ..registered.add('rotated');
        await pumpEventQueue();
        h.gateway.registerError = null;
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        final attempts = h.analytics.events.where((e) => e.name == event.name);
        expect(
          attempts.map((e) => (e.parameters['phase'], e.parameters['outcome'])),
          [
            ('opt_in', 'app_check_forbidden'),
            ('opt_in', 'success'),
            ('renewal', 'other'),
            ('retry', 'success'),
          ],
        );
        h.expectLogsClean();

        await h.telemetry.setCollectionEnabled(enabled: false);
        h.gateway
          ..fid = 'rotated-again'
          ..registered.add('rotated-again');
        await pumpEventQueue();
        expect(attempts, hasLength(4));
      },
    );

    test(
      'Android registration events exclude iOS and permission denial',
      () async {
        await h.start();
        await h.telemetry.setCollectionEnabled(enabled: true);
        h.gateway.permission = false;
        expect(await h.controller.enable(), PushSetupFailure.permissionDenied);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        h.gateway
          ..permission = true
          ..fid = null;
        expect(await h.controller.enable(), PushSetupFailure.tokenUnavailable);
        expect(h.analytics.events, isEmpty);
        expect(
          h.logger.events.map((e) => e.message),
          isNot(contains('android_registration')),
        );
      },
    );

    test('an FCM timeout stops before App Check', () async {
      await h.start();
      await h.telemetry.setCollectionEnabled(enabled: true);
      final gate = Completer<void>();
      h.gateway.registrationGate = gate;
      final result = h.controller.enable();
      await pumpEventQueue();
      gate.completeError(TimeoutException(_fid));
      expect(await result, PushSetupFailure.tokenUnavailable);
      expect(h.gateway.registrations, isEmpty);
      expect(h.analytics.events.single.parameters['outcome'], 'fcm_timeout');
      expect(
        h.gateway.calls,
        containsAllInOrder(['autoInit:false', 'unregisterInstallation']),
      );
      expect(h.gateway.calls, isNot(contains('deleteInstallation')));
      h.expectLogsClean();
    });

    group('Android registration compatibility', () {
      setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
      tearDown(() => debugDefaultTargetPlatformOverride = null);

      test('a callback timeout rolls back FCM before App Check', () async {
        await h.start();
        h.gateway.installationError = TimeoutException(_fid);
        expect(await h.controller.enable(), PushSetupFailure.tokenUnavailable);
        expect(
          h.gateway.calls,
          containsAllInOrder(['autoInit:false', 'unregisterInstallation']),
        );
        expect(h.gateway.registrations, isEmpty);
        expect(
          h.logger.events.map((event) => event.message),
          contains('fcm_timeout'),
        );
        h.expectLogsClean();
      });

      test('callbacks and resumes respect App Check backoff without checking iOS permission', () async {
        await h.start();
        await h.controller.enable();
        h.gateway
          ..fid = 'fid-b'
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          )
          ..registered.add('fid-b');
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));
        h.gateway.calls.clear();
        h.gateway.registered.add('fid-b');
        h.controller
          ..reportVisibility(foreground: false)
          ..reportVisibility(foreground: true);
        await pumpEventQueue();
        expect(h.gateway.calls, isEmpty);
        expect(h.state.failure, isNull);
      });
    });

    group('iOS registration', () {
      setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
      tearDown(() => debugDefaultTargetPlatformOverride = null);

      test(
        'a rotating activity token refreshes only reachable host tickets',
        () async {
          await h.start();
          h.controller.setLiveActivityToken('before-opt-in');
          expect(await h.controller.enable(), isNull);
          expect(h.gateway.registrations.single['liveActivityToken'], isNull);
          h.controller.setLiveActivityToken('activity-first');
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(1));

          final link = _FakeLink(connectionId: 10, hostId: 2);
          h.links.add(link);
          final gate = h.gateway.ticketGate = Completer<void>();
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(
            h.gateway.registrations.last['liveActivityToken'],
            'activity-first',
          );
          h.controller.setLiveActivityToken('activity-next');
          gate.complete();
          await pumpEventQueue();
          await h.controller.syncNow();
          expect(
            h.gateway.registrations.last['liveActivityToken'],
            'activity-next',
          );
          final register = link.commands.lastWhere(
            (command) => command['type'] == 'push_register',
          );
          expect((register['push']! as Map)['ticket'], '$_ticket-3');
          expect(link.commands.toString(), isNot(contains('activity-')));
          expect(h.secrets.values.toString(), isNot(contains('activity-')));

          h.controller.setLiveActivityToken('activity-next');
          h.controller.setLiveActivityToken(null);
          await h.controller.syncNow();
          await h.controller.disable();
          h.controller.setLiveActivityToken('after-opt-out');
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(3));
          h.expectLogsClean();
        },
      );

      test(
        'an incomplete opt-in retires a confirmed FCM registration',
        () async {
          await h.start();
          h.gateway.installationError = const IosFcmRegistrationException(
            fcmRegistered: true,
          );
          expect(
            await h.controller.enable(),
            PushSetupFailure.tokenUnavailable,
          );
          expect(h.state.enabled, isFalse);
          expect(
            h.gateway.calls,
            containsAllInOrder(['autoInit:false', 'unregisterInstallation']),
          );
          expect(h.gateway.registrations, isEmpty);
          expect(h.secrets.values, isEmpty);
          h.expectLogsClean();
        },
      );

      void resume() {
        h.controller.reportVisibility(foreground: false);
        h.controller.reportVisibility(foreground: true);
      }

      Future<void> afterMinutes(int minutes) async {
        h.now = h.now.add(Duration(minutes: minutes));
        await h.controller.syncNow();
        await pumpEventQueue();
      }

      Future<Completer<void>> holdRenewal() async {
        await h.start();
        await h.controller.enable();
        final gate = Completer<void>();
        h.gateway
          ..calls.clear()
          ..ticketGate = gate
          ..fid = 'fid-b'
          ..registered.add('fid-b');
        await pumpEventQueue();
        expect(h.gateway.registrations.last['fid'], 'fid-b');
        return gate;
      }

      for (final (event, callback, resumed) in [
        ('callback', true, false),
        ('resume', false, true),
        ('callback and resume', true, true),
        ('duplicate callback', false, false),
      ]) {
        test('FID $event during ticket renewal is reconciled once', () async {
          final gate = await holdRenewal();
          // FCM also reports the FID that register() just returned.
          h.gateway.registered.add('fid-b');
          if (callback || resumed) h.gateway.fid = 'fid-c';
          if (callback) {
            h.gateway.registered
              ..add('fid-c')
              ..add('fid-c');
          }
          if (resumed) {
            resume();
            resume();
          }
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(2));
          gate.complete();
          await pumpEventQueue();
          await h.controller.syncNow();
          await pumpEventQueue();

          expect(h.gateway.registrations.last['fid'], h.gateway.fid);
          // Redelivery of the current FID must not spend another attestation.
          h.gateway.registered.add(h.gateway.fid!);
          await pumpEventQueue();
          expect(h.gateway.registrations.map((r) => r['fid']), [
            _fid,
            'fid-b',
            if (callback || resumed) 'fid-c',
          ]);
          final stored = await PushDeviceStore(secrets: h.secrets).load();
          expect(
            stored!.ticket,
            callback || resumed ? '$_ticket-3' : '$_ticket-2',
          );
          // At most one check between B's registration and C's registration.
          expect(
            h.gateway.calls
                .where((call) => call == 'registerInstallation')
                .length,
            lessThanOrEqualTo(callback || resumed ? 3 : 1),
          );
          h.expectLogsClean();
        });
      }

      test(
        'FID callback is rechecked against the latest installation',
        () async {
          final gate = await holdRenewal();
          // A notification for C is already stale by the time B is saved.
          h.gateway
            ..registered.add('fid-c')
            ..fid = 'fid-d';
          await pumpEventQueue();
          gate.complete();
          await pumpEventQueue();
          expect(h.gateway.registrations.map((r) => r['fid']), [
            _fid,
            'fid-b',
            'fid-d',
          ]);
        },
      );

      test(
        'FID rotation during renewal cannot re-register after opt-out',
        () async {
          final gate = await holdRenewal();
          h.gateway
            ..fid = 'fid-c'
            ..registered.add('fid-c');
          await pumpEventQueue();
          final disabled = h.controller.disable();
          gate.complete();
          await disabled;
          await pumpEventQueue();
          expect(h.state.enabled, isFalse);
          expect(h.gateway.calls.last, 'deleteInstallation');
          expect(h.gateway.registrations, hasLength(2));
        },
      );

      test(
        'FID rotation and resume during a failed renewal respect backoff',
        () async {
          final gate = await holdRenewal();
          h.gateway
            ..registerError = const PushSetupException(
              PushSetupFailure.appCheckFailed,
            )
            ..fid = 'fid-c'
            ..registered.add('fid-c');
          resume();
          await pumpEventQueue();
          gate.complete();
          await pumpEventQueue();
          h.gateway.registered.add('fid-c');
          resume();
          await afterMinutes(0);
          expect(h.gateway.registrations, hasLength(2));
          expect(h.state.failure, PushSetupFailure.appCheckFailed);
          await afterMinutes(1);
          expect(h.gateway.registrations.last['fid'], 'fid-c');
          h.gateway
            ..registerError = null
            ..registered.add('fid-c');
          resume();
          await afterMinutes(1);
          expect(h.gateway.registrations, hasLength(3));
          await afterMinutes(1);
          expect(h.gateway.registrations.map((r) => r['fid']), [
            _fid,
            'fid-b',
            'fid-c',
            'fid-c',
          ]);
          expect(h.state.failure, isNull);
        },
      );

      test(
        'a host that dropped its ticket stays unconfirmed until reattach',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..testResult = 'unregistered';
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          expect(h.state.registeredHostIds, {1});
          final ticket = Completer<void>();
          h.gateway.ticketGate = ticket;
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationRejected,
          );
          h.links.clear();
          ticket.complete();
          await pumpEventQueue();
          await h.controller.syncNow();
          expect(h.state.registeredHostIds, isEmpty);
          expect(h.state.failure, isNull);
          await h.restart();
          expect(h.state.registeredHostIds, isEmpty);
          h.links.add(_FakeLink(connectionId: 11, hostId: 1));
          await h.controller.syncNow();
          expect(h.state.registeredHostIds, {1});
          h.links.clear();
          await h.restart();
          expect(h.state.registeredHostIds, {1});
        },
      );

      test('a late B echo cannot erase the rotation to C', () async {
        final gate = await holdRenewal();
        h.gateway.fid = 'fid-c';
        h.gateway.registered
          ..add('fid-b')
          ..add('fid-c')
          ..add('fid-b');
        await pumpEventQueue();
        gate.complete();
        await pumpEventQueue();
        expect(h.gateway.registrations.map((r) => r['fid']), [
          _fid,
          'fid-b',
          'fid-c',
        ]);
        h.expectLogsClean();
      });

      test(
        'a late FCM callback retires the failed attempt only once',
        () async {
          final native = Completer<void>();
          h.gateway.installationError = IosFcmRegistrationException(
            pendingRegistration: native.future,
          );
          await h.start();
          await h.controller.enable();
          h.gateway.registered.add(_fid);
          await pumpEventQueue();
          expect(h.gateway.calls.last, 'unregisterInstallation');
          native.complete();
          await pumpEventQueue();
          expect(
            h.gateway.calls.where((c) => c == 'unregisterInstallation'),
            hasLength(1),
          );
          expect(h.gateway.registered.hasListener, isFalse);
          expect(h.state.enabled, isFalse);
          h.expectLogsClean();
        },
      );

      test(
        'late confirmation waits for a newer opt-in still getting its ticket',
        () async {
          final native = Completer<void>();
          await h.start();
          h.gateway.installationError = IosFcmRegistrationException(
            pendingRegistration: native.future,
          );
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway
            ..installationError = null
            ..ticketGate = gate;
          final retry = h.controller.enable();
          await pumpEventQueue();
          native.complete();
          await pumpEventQueue();
          gate.complete();
          expect(await retry, isNull);
          await pumpEventQueue();
          expect(h.state.enabled, isTrue);
          expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
        },
      );

      test('a retry callback cannot retire a failed opt-in twice', () async {
        final pending = Completer<void>();
        await h.start();
        h.gateway.installationError = IosFcmRegistrationException(
          pendingRegistration: pending.future,
        );
        await h.controller.enable();
        final gate = Completer<void>();
        h.gateway
          ..installationError = null
          ..ticketGate = gate
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          );
        final retry = h.controller.enable();
        await pumpEventQueue();
        h.gateway.registered.add(_fid);
        await pumpEventQueue();
        gate.complete();
        expect(await retry, PushSetupFailure.appCheckFailed);
        pending.completeError(Exception('offline'));
        await pumpEventQueue();
        expect(
          h.gateway.calls.where((call) => call == 'unregisterInstallation'),
          hasLength(1),
        );
      });

      for (final retry in [false, true]) {
        test(
          'late native success respects a newer opt-in (retry=$retry)',
          () async {
            final pending = Completer<void>();
            h.gateway.installationError = IosFcmRegistrationException(
              pendingRegistration: pending.future,
            );
            await h.start();
            expect(
              await h.controller.enable(),
              PushSetupFailure.tokenUnavailable,
            );
            expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
            if (retry) {
              h.gateway.installationError = null;
              expect(await h.controller.enable(), isNull);
            }
            pending.complete();
            await pumpEventQueue();
            expect(h.gateway.calls.contains('unregisterInstallation'), !retry);
            expect(h.gateway.calls, isNot(contains('deleteInstallation')));
            expect(h.state.enabled, retry);
            h.expectLogsClean();
          },
        );
      }

      test(
        'persistent FID check failures back off and success resets the delay',
        () async {
          await h.start();
          await h.controller.enable();
          const failure = PushSetupException(PushSetupFailure.apnsUnavailable);
          h.gateway
            ..calls.clear()
            ..installationError = failure;
          resume();
          await pumpEventQueue();
          await afterMinutes(1);
          await afterMinutes(1);
          expect(h.gateway.calls, hasLength(2));
          h.gateway.installationError = null;
          await afterMinutes(1);
          expect(h.gateway.calls, hasLength(3));
          expect(h.state.failure, isNull);
          h.gateway.installationError = failure;
          resume();
          await pumpEventQueue();
          await afterMinutes(1);
          expect(h.gateway.calls, hasLength(5));
          await h.controller.disable();
          h.gateway.calls.clear();
          await afterMinutes(60);
          expect(h.gateway.calls, isEmpty);
        },
      );

      test(
        'correcting a fast clock lets a foreground sync retry FCM',
        () async {
          await h.start();
          await h.controller.enable();
          h.now = h.now.add(const Duration(days: 1));
          h.gateway
            ..calls.clear()
            ..installationError = const PushSetupException(
              PushSetupFailure.apnsUnavailable,
            );
          resume();
          await pumpEventQueue();
          expect(h.state.failure, PushSetupFailure.apnsUnavailable);
          h.now = h.now.subtract(const Duration(days: 1));
          h.gateway.installationError = null;
          await afterMinutes(0);
          expect(h.gateway.calls, [
            'registerInstallation',
            'registerInstallation',
          ]);
          expect(h.state.failure, isNull);
          expect(h.gateway.registrations, hasLength(1));
        },
      );

      test('settled FID retries keep their deadlines across resumes and permission changes', () async {
        await h.start();
        await h.controller.enable();
        h.gateway
          ..calls.clear()
          ..installationError = const PushSetupException(
            PushSetupFailure.apnsUnavailable,
          );
        resume();
        await pumpEventQueue();
        h.gateway.permission = false;
        resume();
        await pumpEventQueue();
        expect(h.state.failure, PushSetupFailure.permissionDenied);
        h.gateway.permission = true;
        await h.controller.recheckPermission();
        expect(h.state.failure, PushSetupFailure.apnsUnavailable);
        expect(h.gateway.calls, [
          'registerInstallation',
          'hasPermission',
          'hasPermission',
        ]);
        await afterMinutes(1);
        h.gateway.calls.clear();
        resume();
        await afterMinutes(1);
        expect(h.gateway.calls, ['hasPermission']);
        h.gateway.installationError = null;
        await afterMinutes(1);
        expect(h.gateway.calls, ['hasPermission', 'registerInstallation']);
        expect(h.state.failure, isNull);
        expect(h.gateway.registrations, hasLength(1));
      });

      for (final automatic in [true, false]) {
        test(
          'one return restores an overdue ticket (automatic=$automatic)',
          () async {
            await h.start();
            await h.controller.enable();
            await h.controller.setHostEnabled(2, enabled: false);
            h.gateway
              ..calls.clear()
              ..installationError = const PushSetupException(
                PushSetupFailure.permissionDenied,
              );
            resume();
            await pumpEventQueue();
            expect(h.state.failure, PushSetupFailure.permissionDenied);
            h.now = h.now.add(pushTicketRefreshAge);
            h.gateway.installationError = null;
            if (automatic) {
              resume();
            } else {
              await h.controller.recheckPermission();
            }
            await pumpEventQueue();
            expect(h.state.failure, isNull);
            expect(h.state.enabled, isTrue);
            expect(h.state.disabledHostIds, contains(2));
            expect(h.gateway.calls, [
              'registerInstallation',
              'registerInstallation',
              'register',
            ]);
            expect(h.gateway.registrations, hasLength(2));
          },
        );
      }

      test(
        'returning after a denied opt-in never opts in or prompts',
        () async {
          await h.start();
          h.gateway.permission = false;
          await h.controller.enable();
          h.gateway
            ..calls.clear()
            ..permission = true;
          resume();
          await pumpEventQueue();
          expect(h.gateway.calls, ['hasPermission']);
          expect(h.state.failure, isNull);
          expect(h.state.enabled, isFalse);
        },
      );

      test('a successful renewal clears a failed check deadline before reconciling a rotation', () async {
        await h.start();
        await h.controller.enable();
        final check = Completer<void>();
        final ticket = Completer<void>();
        h.gateway.registrationGate = check;
        resume();
        await pumpEventQueue();
        h.gateway
          ..registrationGate = null
          ..ticketGate = ticket
          ..fid = 'fid-b'
          ..registered.add('fid-b');
        await pumpEventQueue();
        check.completeError(
          const PushSetupException(PushSetupFailure.apnsUnavailable),
        );
        await pumpEventQueue();
        expect(h.gateway.registrations.last['fid'], 'fid-b');
        h.gateway
          ..fid = 'fid-c'
          ..registered.add('fid-c');
        await pumpEventQueue();
        ticket.complete();
        await pumpEventQueue();
        expect(h.gateway.registrations.map((r) => r['fid']), [
          _fid,
          'fid-b',
          'fid-c',
        ]);
        expect(h.state.failure, isNull);
      });

      test('manual permission check waits for overdue renewal', () async {
        await h.start();
        await h.controller.enable();
        h.gateway.installationError = const PushSetupException(
          PushSetupFailure.permissionDenied,
        );
        resume();
        await pumpEventQueue();
        h.now = h.now.add(pushTicketRefreshAge);
        final gate = Completer<void>();
        h.gateway
          ..installationError = null
          ..ticketGate = gate;
        var completed = false;
        final check = h.controller.recheckPermission().then(
          (_) => completed = true,
        );
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));
        expect(completed, isFalse);
        gate.complete();
        await check;
        expect(h.state.failure, isNull);
      });

      test('chained resumes during failing checks cannot bypass backoff indefinitely', () async {
        await h.start();
        await h.controller.enable();
        final first = Completer<void>();
        final second = Completer<void>();
        h.gateway
          ..calls.clear()
          ..registrationGate = first;
        resume();
        await pumpEventQueue();
        h.gateway.registrationGate = second;
        resume();
        first.completeError(
          const PushSetupException(PushSetupFailure.apnsUnavailable),
        );
        await pumpEventQueue();
        h.gateway.registrationGate = null;
        resume();
        second.completeError(
          const PushSetupException(PushSetupFailure.apnsUnavailable),
        );
        await pumpEventQueue();
        expect(h.gateway.calls, [
          'registerInstallation',
          'registerInstallation',
          'hasPermission',
        ]);
        await afterMinutes(1);
        expect(h.state.failure, PushSetupFailure.apnsUnavailable);
        await afterMinutes(1);
        expect(h.state.failure, isNull);
      });

      test(
        'a queued resume clears an older failed check and its retry',
        () async {
          await h.start();
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway
            ..calls.clear()
            ..registrationGate = gate;
          resume();
          await pumpEventQueue();
          h.gateway.registrationGate = null;
          resume();
          gate.completeError(
            const PushSetupException(PushSetupFailure.apnsUnavailable),
          );
          await pumpEventQueue();
          expect(h.state.failure, isNull);
          await afterMinutes(1);
          expect(h.gateway.calls, [
            'registerInstallation',
            'registerInstallation',
          ]);
        },
      );

      test(
        'revocation and restoration during backoff only check permission',
        () async {
          await h.start();
          await h.controller.enable();
          h.now = h.now.add(pushTicketRefreshAge);
          h.gateway.registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          );
          resume();
          await pumpEventQueue();
          h.gateway
            ..calls.clear()
            ..permission = false;
          resume();
          await pumpEventQueue();
          expect(h.state.failure, PushSetupFailure.permissionDenied);
          h.gateway.permission = true;
          await h.controller.recheckPermission();
          expect(h.state.failure, PushSetupFailure.appCheckFailed);
          expect(h.gateway.calls, ['hasPermission', 'hasPermission']);
          h.gateway.registerError = null;
          await afterMinutes(1);
          expect(h.state.failure, isNull);
          expect(h.gateway.registrations, hasLength(3));
        },
      );

      test(
        'a resume queued during a denied renewal can recover immediately',
        () async {
          await h.start();
          await h.controller.enable();
          h.now = h.now.add(pushTicketRefreshAge);
          final gate = Completer<void>();
          h.gateway
            ..calls.clear()
            ..registrationGate = gate;
          resume();
          await pumpEventQueue();
          h.gateway.registrationGate = null;
          resume();
          gate.completeError(
            const PushSetupException(PushSetupFailure.permissionDenied),
          );
          await pumpEventQueue();
          expect(h.state.failure, isNull);
          expect(h.gateway.calls, [
            'registerInstallation',
            'registerInstallation',
            'register',
          ]);
        },
      );

      test(
        'a denied renewal pauses until a check and does not inflate backoff',
        () async {
          await h.start();
          await h.controller.enable();
          h.now = h.now.add(pushTicketRefreshAge);
          h.gateway
            ..calls.clear()
            ..installationError = const PushSetupException(
              PushSetupFailure.permissionDenied,
            );
          resume();
          await pumpEventQueue();
          await afterMinutes(5);
          expect(h.gateway.calls, ['registerInstallation']);
          h.gateway
            ..installationError = null
            ..registerError = const PushSetupException(
              PushSetupFailure.appCheckFailed,
            );
          await h.controller.recheckPermission();
          await pumpEventQueue();
          expect(h.state.failure, PushSetupFailure.appCheckFailed);
          h.gateway.registerError = null;
          await afterMinutes(1);
          expect(h.state.failure, isNull);
        },
      );

      test(
        'a rejected test send queues repair within renewal backoff',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          h.now = h.now.add(pushTicketRefreshAge);
          h.gateway.registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          );
          resume();
          await pumpEventQueue();
          h.gateway
            ..calls.clear()
            ..registerError = null;
          link.testResult = 'unregistered';
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationRejected,
          );
          await pumpEventQueue();
          expect(h.gateway.calls, isEmpty);
          expect(h.state.failure, PushSetupFailure.appCheckFailed);
          await afterMinutes(1);
          expect(h.gateway.calls, [
            'unregisterInstallation',
            'registerInstallation',
            'register',
          ]);
          expect(h.state.failure, isNull);
        },
      );

      test(
        'an iOS resume can retry before attestation after one minute',
        () async {
          await h.start();
          await h.controller.enable();
          h.gateway
            ..installationError = const PushSetupException(
              PushSetupFailure.apnsUnavailable,
            )
            ..fid = 'fid-b'
            ..registered.add('fid-b');
          await pumpEventQueue();
          await afterMinutes(1);
          h.gateway.installationError = null;
          // Even a resume cannot retry immediately after the second failure.
          resume();
          await pumpEventQueue();
          expect(h.state.failure, PushSetupFailure.apnsUnavailable);
          await afterMinutes(1);
          expect(h.gateway.registrations, hasLength(1));
          resume();
          await pumpEventQueue();
          expect(h.gateway.registrations.last['fid'], 'fid-b');
          expect(h.state.failure, isNull);
        },
      );

      test(
        'repeated refusals during iOS repair preserve the new registration',
        () async {
          await h.start();
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway
            ..calls.clear()
            ..ticketGate = gate;
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..registerResult = 'token_unregistered'
            ..testResult = 'unregistered';
          h.links.add(link);
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(2));
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationRejected,
          );
          h.gateway.registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          );
          gate.complete();
          await pumpEventQueue();
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationRejected,
          );
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(2));
          h.gateway.registerError = null;
          await afterMinutes(1);
          expect(h.gateway.registrations, hasLength(3));
          expect(
            h.gateway.calls.where((call) => call == 'unregisterInstallation'),
            hasLength(1),
          );
          expect(h.state.failure, isNull);
        },
      );

      test(
        'a failed check retries without spending another attestation',
        () async {
          await h.start();
          await h.controller.enable();
          h.gateway
            ..calls.clear()
            ..installationError = const PushSetupException(
              PushSetupFailure.tokenUnavailable,
            );
          resume();
          await pumpEventQueue();
          expect(h.state.enabled, isTrue);
          expect(h.state.failure, PushSetupFailure.tokenUnavailable);
          expect(h.gateway.calls, ['registerInstallation']);
          h.gateway.installationError = null;
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.calls, hasLength(1));

          h.now = h.now.add(pushRegistrationRetryInterval);
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.calls, [
            'registerInstallation',
            'registerInstallation',
          ]);
          expect(h.state.failure, isNull);
          expect(h.gateway.registrations, hasLength(1));
          h.expectLogsClean();
        },
      );

      test(
        'a resumed weekly renewal respects backoff and keeps its ticket',
        () async {
          await h.start();
          await h.controller.enable();
          final saved = Map.of(h.secrets.values);
          h.now = h.now.add(pushTicketRefreshAge);
          h.gateway.registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          );
          resume();
          await pumpEventQueue();
          resume();
          await pumpEventQueue();

          expect(h.gateway.registrations, hasLength(2));
          expect(h.secrets.values, saved);
          expect(h.state.enabled, isTrue);
          expect(h.state.failure, PushSetupFailure.appCheckFailed);
          expect(
            h.logger.events
                .singleWhere(
                  (event) => event.message == 'ticket_refresh_failed',
                )
                .fields['failure'],
            'appCheckFailed',
          );

          h.gateway.registerError = null;
          h.now = h.now.add(pushRegistrationRetryInterval);
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(3));
          expect(h.state.failure, isNull);
          h.expectLogsClean();
        },
      );

      test('revoked permission recovers on return without prompting', () async {
        await h.start();
        await h.controller.enable();
        h.gateway
          ..calls.clear()
          ..installationError = const PushSetupException(
            PushSetupFailure.permissionDenied,
          );
        resume();
        await pumpEventQueue();
        expect(h.state.failure, PushSetupFailure.permissionDenied);
        expect(h.state.enabled, isTrue);
        h.gateway.installationError = null;
        resume();
        await pumpEventQueue();
        expect(h.state.failure, isNull);
        expect(h.gateway.calls, [
          'registerInstallation',
          'registerInstallation',
        ]);
      });
    });

    test('a missing FID is reported and cleaned up', () async {
      h.gateway.fid = null;
      await h.start();

      expect(await h.controller.enable(), PushSetupFailure.tokenUnavailable);
      expect(h.gateway.calls, isNot(contains('register')));
      expect(h.secrets.values, isEmpty);
    });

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
      expect(await hasPushNotificationChoice(h.settings), isTrue);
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

      test(
        'an unrelated blocked SSH sync cannot delay the device mute',
        () async {
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          final gate = Completer<void>();
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..registerGate = gate;
          h.links.add(link);
          final blocked = h.controller.syncNow();
          try {
            await pumpEventQueue();
            expect(link.types, contains('push_register'));
            final until = h.now.add(const Duration(hours: 1));
            await h.editHost(
              2,
              const HostNotificationPrefs().withMuteUntil(until),
            );
            final cached = PushNotificationContext.decode(h.context.stored)!;
            final host = cached.hostIds.keys.singleWhere(
              (ref) => cached.hostIds[ref] == 2,
            );
            expect(cached.mutedUntilMs[host], until.millisecondsSinceEpoch);
          } finally {
            gate.complete();
            await blocked;
          }
          await h.controller.disable();
          expect(h.context.stored, isNull);
        },
      );

      test('opt-out removes a mute context write still in flight', () async {
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        final gate = Completer<void>();
        h.context.writeGate = gate;
        await h.editHost(
          1,
          const HostNotificationPrefs().withMuteUntil(
            h.now.add(const Duration(hours: 1)),
          ),
        );
        final disabled = h.controller.disable();
        await pumpEventQueue();
        gate.complete();
        await disabled;
        await pumpEventQueue();
        expect(h.context.stored, isNull);
        expect(h.state.enabled, isFalse);
      });

      test(
        'early unmute replaces a registration whose reply was lost',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          link.loseRegisterReply = true;
          await h.editHost(
            1,
            const HostNotificationPrefs().withMuteUntil(
              h.now.add(const Duration(hours: 1)),
            ),
          );
          await h.controller.syncNow();
          expect(lastOf(link, 'push_register')['events'], isEmpty);
          link.loseRegisterReply = false;
          await h.editHost(1, const HostNotificationPrefs());
          await h.controller.syncNow();
          expect(
            lastOf(link, 'push_register')['events'],
            const HostNotificationPrefs().pushEvents,
          );
        },
      );

      test('mute, edits, expiry and early unmute refresh registration and cached context', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.terminalNotifications = false;
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        final until = h.now.add(const Duration(hours: 1));
        final muted = const HostNotificationPrefs().withMuteUntil(until);
        await h.editHost(1, muted);
        await h.controller.syncNow();
        Map<String, Object?> registration() => lastOf(link, 'push_register');
        final hostRef = registration()['hostRef']! as String;
        expect(registration()['events'], isEmpty);
        // The legacy fake only echoes events, not resumeEvents.
        expect(h.state.legacyMuteHostIds, {1});
        expect(h.state.linkedHostIds, {1});
        expect(
          registration()['muteForMs'],
          const Duration(hours: 1).inMilliseconds,
        );
        expect(registration()['resumeEvents'], [
          'attention',
          'finished',
          'bell',
        ]);
        expect(h.state.disabledHostIds, isEmpty);

        h.now = h.now.add(const Duration(minutes: 45));
        final changed = muted.withPreset(HostNotificationPreset.attention);
        await h.editHost(1, changed);
        await h.controller.syncNow();
        expect(
          registration()['muteForMs'],
          const Duration(minutes: 15).inMilliseconds,
        );
        expect(registration()['resumeEvents'], ['attention']);
        expect(registration()['events'], isEmpty);
        final cached = PushNotificationContext.decode(h.context.stored)!;
        expect(cached.mutedUntilMs, {hostRef: until.millisecondsSinceEpoch});
        final request = PushEvent(
          hostRef: hostRef,
          kind: PushEventKind.permission,
          timestamp: h.now,
        );
        expect(cached.allows(request, now: h.now), isFalse);
        expect(cached.allows(request, now: until), isTrue);
        expect(cached.allowed[hostRef], {'attention'});

        // No link at expiry: the legacy helper still needs an ordinary
        // registration even though the device mute has ended.
        h.links.clear();
        h.now = until;
        await h.controller.syncNow();
        expect(h.state.linkedHostIds, isEmpty);
        expect(h.state.legacyMuteHostIds, {1});
        h.links.add(link);
        await h.controller.syncNow();
        expect(h.state.linkedHostIds, {1});
        expect(registration()['events'], ['attention']);
        expect(registration().containsKey('muteForMs'), isFalse);
        expect(h.state.legacyMuteHostIds, isEmpty);

        await h.editHost(
          1,
          changed.withMuteUntil(until.add(const Duration(hours: 1))),
        );
        await h.controller.syncNow();
        expect(registration()['events'], isEmpty);
        await h.editHost(1, changed.withMuteUntil(null));
        await h.controller.syncNow();
        expect(registration()['events'], ['attention']);
        expect(
          PushNotificationContext.decode(h.context.stored)!.mutedUntilMs,
          isEmpty,
        );
        expect(h.gateway.registrations, hasLength(1));
      });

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

      test('a mute takes back a legacy unfiltered registration even with every kind on', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1)
          ..filtersEvents = false;
        h.links.add(link);
        h.hostPrefs[1] = const HostNotificationPrefs().withMuteUntil(
          h.now.add(const Duration(minutes: 15)),
        );
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        expect(lastOf(link, 'push_register')['events'], isEmpty);
        expect(
          link.types,
          containsAllInOrder(['push_register', 'push_unregister']),
        );
        expect(h.state.registeredHostIds, isEmpty);
      });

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

      test(
        'a failed startup host lookup recovers an opt-out without another edit',
        () async {
          final link = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          expect(h.state.registeredHostIds, {1});

          h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
          h.hostSettingsFail = true;
          link.commands.clear();
          await h.restart();
          await h.controller.syncNow();
          final cached = PushNotificationContext.decode(h.context.stored)!;
          final hostRef = cached.hostIds.keys.singleWhere(
            (ref) => cached.hostIds[ref] == 1,
          );
          expect(cached.allowed[hostRef], isEmpty);
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationUnavailable,
          );
          expect(link.commands, isEmpty);

          h.hostSettingsFail = false;
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.state.disabledHostIds, {1});
          expect(link.types, contains('push_unregister'));
          expect(h.state.registeredHostIds, isEmpty);
          expect(await h.controller.sendTest(), PushTestOutcome.noEnabledHost);
          expect(link.types, isNot(contains('push_test_targeted')));
          expect(link.types, isNot(contains('push_register')));
          await h.editHost(1, const HostNotificationPrefs());
          await h.controller.syncNow();
          expect(h.state.disabledHostIds, isEmpty);
          expect(link.types, contains('push_register'));
        },
      );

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

      test('background presence covers local windows and bridges across mute expiry', () async {
        const bridge = '0123456789abcdef0123456789abcdef';
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        h.alertListeners.add(link.connectionId);
        h.bridgesByHost[1] = [bridge];
        final until = h.now.add(const Duration(seconds: 1));
        final prefs = const HostNotificationPrefs().withMuteUntil(until);
        h.hostPrefs[1] = prefs;
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: false);
        await h.controller.syncNow();

        expect(lastOf(link, 'push_register')['muteForMs'], 1000);
        final presence = lastOf(link, 'push_presence');
        expect(presence['local'], isTrue);
        expect(presence['alerts'], isTrue);
        expect(presence['notices'], isTrue);
        expect(presence['bridges'], [bridge]);
        expect(presence['hostRef'], lastOf(link, 'push_register')['hostRef']);
        expect(
          HostNotificationKind.values.where(
            (kind) => prefs.allows(kind, now: h.now),
          ),
          isEmpty,
        );

        // Local delivery resumes before any new registration or heartbeat.
        h.now = until;
        expect(
          HostNotificationKind.values.every(
            (kind) => prefs.allows(kind, now: h.now),
          ),
          isTrue,
        );
        await h.controller.syncNow();
        expect(lastOf(link, 'push_presence'), presence);
        expect(lastOf(link, 'push_register')['events'], prefs.pushEvents);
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

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      group('test registration snapshot on ${platform.name}', () {
        setUp(() => debugDefaultTargetPlatformOverride = platform);
        tearDown(() => debugDefaultTargetPlatformOverride = null);
        test('a targeted test keeps the saved host muted and verifies its identity', () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..supportsMute = true;
          h.links.add(link);
          final until = h.now.add(const Duration(minutes: 15));
          h.hostPrefs[1] = const HostNotificationPrefs().withMuteUntil(until);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          final registration =
              link.commands.lastWhere(
                    (command) => command['type'] == 'push_register',
                  )['push']!
                  as Map;
          expect(registration['events'], isEmpty);
          expect(registration['resumeEvents'], contains('attention'));
          expect(h.state.legacyMuteHostIds, isEmpty);
          final result = await h.controller.sendTestWithResult();
          expect(result.outcome, PushTestOutcome.sent);
          expect(result.hostId, 1);
          final command = link.commands.last;
          expect(command['type'], 'push_test_targeted');
          final selector = command['push']! as Map;
          expect(selector['hostRef'], registration['hostRef']);
          expect(selector['deviceId'], registration['deviceId']);
          expect(selector, isNot(contains('ticket')));
          final ticket = registration['ticket']! as String;
          expect(
            selector['ticketHash'],
            crypto.sha256
                .convert(utf8.encode(ticket))
                .toString()
                .substring(0, 32),
          );
          final context = PushNotificationContext.decode(h.context.stored)!;
          PushEvent event(PushEventKind kind) => PushEvent(
            hostRef: registration['hostRef']! as String,
            kind: kind,
            timestamp: h.now,
          );
          expect(context.allows(event(PushEventKind.test), now: h.now), isTrue);
          expect(
            context.allows(event(PushEventKind.permission), now: h.now),
            isFalse,
          );
          expect(
            context.allows(event(PushEventKind.permission), now: until),
            isTrue,
          );

          link.wrongTarget = 'wrong';
          final unverified = await h.controller.sendTestWithResult();
          expect(unverified.outcome, PushTestOutcome.targetUnverified);
          expect(unverified.hostId, isNull);
          expect(link.types.where((t) => t == 'push_register'), hasLength(1));
          expect(h.hostPrefs[1]!.mutedUntilMs, until.millisecondsSinceEpoch);
          h.expectLogsClean();
        });

        test(
          'cached opt-in cannot authorize a test after a read failure',
          () async {
            final link = _FakeLink(connectionId: 10, hostId: 1);
            h.links.add(link);
            await h.start();
            await h.controller.enable();
            await h.controller.syncNow();
            expect(h.state.registeredHostIds, {1});
            link.commands.clear();

            // A change can reach storage before the host watcher reconciles.
            h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
            h.hostSettingsFail = true;
            final unknown = await h.controller.sendTestWithResult();
            expect(unknown.outcome, PushTestOutcome.registrationUnavailable);
            expect(unknown.hostId, isNull);
            expect(link.types, isNot(contains('push_test_targeted')));

            h.hostSettingsFail = false;
            expect(
              await h.controller.sendTest(),
              PushTestOutcome.noEnabledHost,
            );
            expect(link.types, isNot(contains('push_register')));
            // A missed opt-out is now reconciled by the sync. A bare read
            // cannot undo it until the host watcher confirms the new edit.
            await pumpEventQueue();
            expect(h.state.disabledHostIds, {1});
            expect(link.types, contains('push_unregister'));
            h.hostPrefs[1] = const HostNotificationPrefs();
            expect(
              await h.controller.sendTest(),
              PushTestOutcome.registrationUnavailable,
            );
            expect(link.types, isNot(contains('push_test_targeted')));
            await h.editHost(1, const HostNotificationPrefs());
            expect(await h.controller.sendTest(), PushTestOutcome.sent);
            expect(h.gateway.ticketGeneration, 1);
            h.expectLogsClean();
          },
        );

        test(
          'a remembered opt-out cannot confirm an unreadable choice',
          () async {
            h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
            await h.start();
            await h.controller.enable();
            final link = _FakeLink(connectionId: 10, hostId: 1);
            h.links.add(link);
            expect(
              await h.controller.sendTest(),
              PushTestOutcome.noEnabledHost,
            );

            // The host watcher has not reconciled an external change yet.
            h.hostPrefs[1] = const HostNotificationPrefs();
            h.hostSettingsFail = true;
            final unknown = await h.controller.sendTestWithResult();
            expect(unknown.outcome, PushTestOutcome.registrationUnavailable);
            expect(unknown.hostId, isNull);
            h.hostSettingsFail = false;
            expect(
              await h.controller.sendTest(),
              PushTestOutcome.registrationUnavailable,
            );
            expect(link.types, isNot(contains('push_register')));
            expect(link.types, isNot(contains('push_test_targeted')));
            expect(h.gateway.calls, isNot(contains('unregisterInstallation')));

            await h.editHost(1, const HostNotificationPrefs());
            expect(await h.controller.sendTest(), PushTestOutcome.sent);
            expect(h.gateway.ticketGeneration, 1);
          },
        );

        for (final withDisabled in [false, true]) {
          test(
            'a missing host cannot register (disabled peer: $withDisabled)',
            () async {
              final missing = _FakeLink(connectionId: 10, hostId: 1);
              h.hostIds = () => [2];
              if (withDisabled) {
                h.hostPrefs[2] = const HostNotificationPrefs(
                  pushWhenClosed: false,
                );
                h.links.add(_FakeLink(connectionId: 20, hostId: 2));
              }
              await h.start();
              await h.controller.enable();
              await h.controller.syncNow();
              h.links.add(missing);
              final result = await h.controller.sendTestWithResult();
              expect(result.outcome, PushTestOutcome.registrationUnavailable);
              expect(result.hostId, isNull);
              for (final link in h.links) {
                expect(link.types, isNot(contains('push_register')));
                expect(link.types, isNot(contains('push_test_targeted')));
              }

              h.hostIds = () => [1, 2];
              final recovered = await h.controller.sendTestWithResult();
              expect(recovered.outcome, PushTestOutcome.sent);
              expect(recovered.hostId, 1);
              expect(h.gateway.ticketGeneration, 1);
            },
          );
        }

        test(
          'a not_registered retry also requires readable settings',
          () async {
            final link = _FakeLink(connectionId: 10, hostId: 1)
              ..testGate = Completer<void>()
              ..testResults.add('not_registered');
            h.links.add(link);
            await h.start();
            await h.controller.enable();
            final sending = h.controller.sendTestWithResult();
            await pumpEventQueue();
            expect(link.types.last, 'push_test_targeted');
            link.commands.clear();
            h.hostSettingsFail = true;
            link.testGate!.complete();
            final result = await sending;
            expect(result.outcome, PushTestOutcome.registrationUnavailable);
            expect(result.hostId, isNull);
            expect(link.types, isNot(contains('push_register')));
            expect(link.types, isNot(contains('push_test_targeted')));
            h.hostSettingsFail = false;
            expect(await h.controller.sendTest(), PushTestOutcome.sent);
          },
        );

        test(
          'a failed queued pass cannot reuse the first pass for a test',
          () async {
            await h.start();
            await h.controller.enable();
            await h.controller.syncNow();
            final link = _FakeLink(connectionId: 10, hostId: 1)
              ..registerGate = Completer<void>();
            h.links.add(link);
            final first = h.controller.syncNow();
            await pumpEventQueue();
            expect(link.types, ['push_register']);
            final sending = h.controller.sendTestWithResult();
            h.hostSettingsFail = true;
            link.registerGate!.complete();
            await first;
            expect(
              (await sending).outcome,
              PushTestOutcome.registrationUnavailable,
            );
            expect(link.types, isNot(contains('push_test_targeted')));
            // Existing presence can continue with the cached preferences.
            link.commands.clear();
            h.controller.reportVisibility(foreground: true, viewedHostId: 1);
            await h.controller.syncNow();
            expect(link.types, contains('push_presence'));
            expect(link.types, isNot(contains('push_register')));
          },
        );

        Future<void> rotate() async {
          h.gateway
            ..fid = 'rotated'
            ..registered.add('rotated');
          await pumpEventQueue();
          expect(h.gateway.ticketGeneration, 2);
        }

        test(
          'a renewal during the first sync repairs the ticket tested',
          () async {
            await h.start();
            await h.controller.enable();
            await h.controller.syncNow();
            final gate = Completer<void>();
            final link = _FakeLink(connectionId: 10, hostId: 1)
              ..registerGate = gate
              ..testResult = 'unregistered';
            h.links.add(link);

            final sending = h.controller.sendTest();
            await pumpEventQueue();
            expect(link.types, ['push_register']);
            await rotate();
            gate.complete();
            expect(await sending, PushTestOutcome.registrationRejected);
            await pumpEventQueue();
            expect(h.gateway.calls, contains('unregisterInstallation'));
            expect(h.gateway.ticketGeneration, 3);
            expect(h.state.registeredHostIds, {1});
            h.expectLogsClean();
          },
        );

        test(
          'not_registered retries the new link and repairs its ticket',
          () async {
            final first = _FakeLink(connectionId: 10, hostId: 1)
              ..testGate = Completer<void>()
              ..testResults.add('not_registered');
            h.links.add(first);
            await h.start();
            await h.controller.enable();
            final sending = h.controller.sendTest();
            await pumpEventQueue();
            expect(first.types.last, 'push_test_targeted');
            final next = _FakeLink(
              connectionId: 11,
              hostId: 1,
              sessionName: 'new',
            )..testResult = 'bad_ticket';
            h.links
              ..clear()
              ..add(next);
            await rotate();
            first.testGate!.complete();
            expect(await sending, PushTestOutcome.registrationRejected);
            await pumpEventQueue();
            expect(
              first.types.where((type) => type == 'push_test_targeted'),
              hasLength(1),
            );
            expect(next.types, contains('push_test_targeted'));
            expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
            expect(h.gateway.ticketGeneration, 3);
            h.expectLogsClean();
          },
        );

        for (final disconnect in [false, true]) {
          test(
            'ticket refusal after ${disconnect ? "disconnect" : "filter change"} still repairs the device',
            () async {
              final link = _FakeLink(connectionId: 10, hostId: 1)
                ..testGate = Completer<void>()
                ..testResult = 'unregistered';
              final other = _FakeLink(connectionId: 11, hostId: 2);
              h.links.addAll([link, other]);
              await h.start();
              await h.controller.enable();
              final sending = h.controller.sendTest();
              await pumpEventQueue();
              if (disconnect) {
                h.links.remove(link);
              } else {
                h.terminalNotifications = false;
              }
              await h.controller.syncNow();
              link.testGate!.complete();
              expect(await sending, PushTestOutcome.registrationRejected);
              await pumpEventQueue();
              expect(h.gateway.calls, contains('unregisterInstallation'));
              expect(h.gateway.ticketGeneration, 2);
              final last = other.commands.lastWhere(
                (c) => c['type'] == 'push_register',
              );
              expect((last['push']! as Map)['ticket'], '$_ticket-2');
            },
          );
        }

        for (final refusal in ['stale_ticket', 'token_unregistered']) {
          test(
            'renewal during a $refusal settings write keeps the new ticket',
            () async {
              h.links.add(_FakeLink(connectionId: 10, hostId: 1));
              await h.start();
              await h.controller.enable();
              await h.controller.syncNow();
              expect(h.state.registeredHostIds, {1});
              h.gateway.calls.clear();

              // A new attachment rejects the old ticket. Rotate it while
              // saving the change from registered to awaiting registration.
              h.links[0] = _FakeLink(connectionId: 11, hostId: 1)
                ..registerResult = refusal;
              final gate = Completer<void>();
              h.settings.awaitingHostsGate = gate;
              final syncing = h.controller.syncNow();
              try {
                await h.settings.awaitingHostsWrite.future;
                expect(h.state.registeredHostIds, isEmpty);
                await rotate();
              } finally {
                gate.complete();
              }
              await syncing;
              await pumpEventQueue();
              await h.controller.syncNow();

              expect(
                h.gateway.calls,
                isNot(contains('unregisterInstallation')),
              );
              expect(h.gateway.ticketGeneration, 2);
              expect(h.state.registeredHostIds, {1});
            },
          );
        }

        test('late refusal cannot invalidate a replacement', () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..testGate = Completer<void>()
            ..testResult = 'unregistered';
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          final sending = h.controller.sendTest();
          await pumpEventQueue();
          expect(link.types.last, 'push_test_targeted');
          await rotate();
          await h.controller.syncNow();
          link.commands.clear();
          link.testGate!.complete();
          expect(await sending, PushTestOutcome.registrationChanged);
          await pumpEventQueue();
          await h.controller.syncNow();
          expect(link.commands, isEmpty);
          expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
          expect(h.gateway.ticketGeneration, 2);
        });
        test(
          'a late missing result on retry leaves its replacement intact',
          () async {
            final link = _FakeLink(connectionId: 10, hostId: 1)
              ..testResults.add('not_registered')
              ..testResult = 'not_registered'
              ..retryGate = Completer<void>();
            h.links.add(link);
            await h.start();
            await h.controller.enable();
            final sending = h.controller.sendTest();
            await pumpEventQueue();
            expect(
              link.types.where((type) => type == 'push_test_targeted'),
              hasLength(2),
            );
            await rotate();
            await h.controller.syncNow();
            link.commands.clear();
            link.retryGate!.complete();
            expect(await sending, PushTestOutcome.registrationChanged);
            await h.controller.syncNow();
            expect(link.commands, isEmpty);
            expect(h.gateway.ticketGeneration, 2);
          },
        );

        test('a retry cannot move to another saved host', () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..testGate = Completer<void>()
            ..testResults.add('not_registered');
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          final sending = h.controller.sendTestWithResult();
          await pumpEventQueue();
          final other = _FakeLink(connectionId: 11, hostId: 2);
          h.links
            ..clear()
            ..add(other);
          link.testGate!.complete();
          final result = await sending;
          expect(result.outcome, PushTestOutcome.registrationChanged);
          expect(result.hostId, isNull);
          expect(other.types, isNot(contains('push_test_targeted')));
          expect(
            link.types.where((type) => type == 'push_test_targeted'),
            hasLength(1),
          );
        });

        test('a test cannot retry across opt-out and a new opt-in', () async {
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..testGate = Completer<void>()
            ..testResults.add('not_registered');
          h.links.add(link);
          await h.start();
          await h.controller.enable();
          final sending = h.controller.sendTest();
          await pumpEventQueue();
          await h.controller.disable();
          await h.controller.enable();
          link.testGate!.complete();
          expect(await sending, PushTestOutcome.registrationChanged);
          expect(
            link.types.where((type) => type == 'push_test_targeted'),
            hasLength(1),
          );
        });
      });
    }

    test(
      'legacy helper never gets an ambiguous device-only fallback',
      () async {
        final link = _FakeLink(connectionId: 10, hostId: 1)..legacyTest = true;
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        final result = await h.controller.sendTestWithResult();
        expect(result.outcome, PushTestOutcome.hostNeedsUpdate);
        expect(result.hostId, isNull);
        expect(link.types, isNot(contains('push_test_targeted')));
        expect(link.types, isNot(contains('push_test')));
        expect(h.state.registeredHostIds, {1});
      },
    );

    test(
      'only a capable enabled alias can be tested on a shared workspace',
      () async {
        final legacy = _FakeLink(connectionId: 10, hostId: 1)
          ..legacyTest = true;
        final current = _FakeLink(connectionId: 11, hostId: 2);
        h.links.addAll([legacy, current]);
        await h.start();
        await h.controller.enable();
        final result = await h.controller.sendTestWithResult();
        expect(result.outcome, PushTestOutcome.sent);
        expect(result.hostId, 2);
        expect(legacy.types, isNot(contains('push_test_targeted')));
        expect(current.types.last, 'push_test_targeted');

        await h.controller.setHostEnabled(2, enabled: false);
        current.commands.clear();
        final blocked = await h.controller.sendTestWithResult();
        expect(blocked.outcome, PushTestOutcome.hostNeedsUpdate);
        expect(blocked.hostId, isNull);
        expect(current.types, isNot(contains('push_test_targeted')));
        expect(legacy.types, isNot(contains('push_test')));
        expect(h.gateway.ticketGeneration, 1);
      },
    );

    test('a wrong registration acknowledgment never enables a test', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1)
        ..wrongRegistration = '00000000000000000000000000000000';
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      final result = await h.controller.sendTestWithResult();
      expect(result.hostId, isNull);
      expect(result.outcome, PushTestOutcome.hostNeedsUpdate);
      expect(link.types, isNot(contains('push_test_targeted')));
    });

    test('a disabled alias or missing acknowledgment cannot attribute or repair a test', () async {
      final active = _FakeLink(connectionId: 10, hostId: 1);
      final disabled = _FakeLink(connectionId: 11, hostId: 2);
      h.links.addAll([active, disabled]);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      expect(active.registeredTarget, isNotNull);
      expect(disabled.registeredTarget, isNotNull);
      expect(active.registeredTarget, isNot(disabled.registeredTarget));
      await h.controller.setHostEnabled(2, enabled: false);
      active.wrongTarget = disabled.registeredTarget;
      for (final missing in [false, true]) {
        active.omitReplyTarget = missing;
        for (final response in [
          'sent',
          'unregistered',
          'bad_ticket',
          'not_registered',
        ]) {
          active
            ..testResult = response
            ..commands.clear();
          final result = await h.controller.sendTestWithResult();
          expect(result.hostId, isNull);
          expect(result.outcome, PushTestOutcome.targetUnverified);
          expect(active.types, ['push_test_targeted']);
        }
      }
      await pumpEventQueue();
      expect(disabled.types, isNot(contains('push_test_targeted')));
      expect(h.gateway.ticketGeneration, 1);
      expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
      expect(h.state.registeredHostIds, {1});
      h.expectLogsClean();
      for (final event in h.logger.events) {
        expect(event.searchableText, isNot(contains(active.registeredTarget)));
        expect(
          event.searchableText,
          isNot(contains(disabled.registeredTarget)),
        );
      }
    });

    test(
      'a previous ticket acknowledgment cannot reject its replacement',
      () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        final old = link.registeredTarget;
        h.gateway
          ..fid = 'rotated'
          ..registered.add('rotated');
        await pumpEventQueue();
        await h.controller.syncNow();
        expect(link.registeredTarget, isNot(old));
        link
          ..wrongTarget = old
          ..testResult = 'unregistered';
        final result = await h.controller.sendTestWithResult();
        await pumpEventQueue();
        expect(result.hostId, isNull);
        expect(result.outcome, PushTestOutcome.targetUnverified);
        expect(h.gateway.ticketGeneration, 2);
        expect(h.gateway.calls, isNot(contains('unregisterInstallation')));
      },
    );

    test('unknown host settings do not imply that push is off', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      h.hostSettingsFail = true;
      await h.start();
      await h.controller.enable();
      final unavailable = await h.controller.sendTestWithResult();
      expect(unavailable.outcome, PushTestOutcome.registrationUnavailable);
      expect(unavailable.hostId, isNull);
      expect(link.types, isNot(contains('push_test_targeted')));

      h.hostSettingsFail = false;
      final recovered = await h.controller.sendTestWithResult();
      expect(recovered.outcome, PushTestOutcome.sent);
      expect(recovered.hostId, 1);
      expect(h.gateway.ticketGeneration, 1);
    });

    test('a second missing registration stops without attesting', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1)
        ..testResult = 'not_registered';
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationUnavailable,
      );
      expect(link.types.where((t) => t == 'push_test_targeted'), hasLength(2));
      expect(h.gateway.ticketGeneration, 1);
    });

    test('sendTest reports what happened', () async {
      await h.start();
      await h.controller.enable();
      expect(await h.controller.sendTest(), PushTestOutcome.noConnectedHost);

      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      final result = await h.controller.sendTestWithResult();
      expect(result.outcome, PushTestOutcome.sent);
      expect(result.hostId, link.hostId);
      final registered =
          link.commands.firstWhere((c) => c['type'] == 'push_register')['push']!
              as Map;
      final testPush = link.commands.lastWhere(
        (c) => c['type'] == 'push_test_targeted',
      )['push'];
      expect(testPush, {
        'deviceId': _deviceId,
        'hostRef': registered['hostRef'],
        'ticketHash': '2b294fec70b5795caf79feaface14483',
      });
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
        containsAllInOrder([
          'push_test_targeted',
          'push_register',
          'push_test_targeted',
        ]),
      );
      expect(h.gateway.registrations, hasLength(renewals));
    });

    for (final withDisabledPeer in [false, true]) {
      test(
        'missing saved choice is unknown (disabled peer: $withDisabledPeer)',
        () async {
          h.hostPrefs[2] = const HostNotificationPrefs(pushWhenClosed: false);
          await h.start();
          await h.controller.enable();
          await h.controller.syncNow();
          h.hostIds = () => [2];
          final missing = _FakeLink(connectionId: 10, hostId: 1);
          h.links.add(missing);
          if (withDisabledPeer) {
            h.links.add(_FakeLink(connectionId: 11, hostId: 2));
          }
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationUnavailable,
          );
          for (final link in h.links) {
            expect(link.types, isNot(contains('push_register')));
            expect(link.types, isNot(contains('push_test_targeted')));
          }
        },
      );
    }

    test('an unknown peer does not block a verified test host', () async {
      h.hostIds = () => [2];
      final missing = _FakeLink(connectionId: 10, hostId: 1);
      final enabled = _FakeLink(connectionId: 11, hostId: 2);
      h.links.addAll([missing, enabled]);
      await h.start();
      await h.controller.enable();
      expect(await h.controller.sendTest(), PushTestOutcome.sent);
      expect(missing.commands, isEmpty);
      expect(enabled.types, contains('push_test_targeted'));
    });

    test('a pending controller opt-out blocks an unconfirmed edit', () async {
      h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
      await h.start();
      await h.controller.enable();
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      expect(await h.controller.sendTest(), PushTestOutcome.noEnabledHost);

      // No host watcher event yet. Recovering another host's missed opt-out
      // must not clear the pending disable for this one.
      h.hostPrefs[1] = const HostNotificationPrefs();
      h.hostSettingsFail = true;
      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationUnavailable,
      );
      h.hostSettingsFail = false;
      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationUnavailable,
      );
      h.hostPrefs[2] = const HostNotificationPrefs(pushWhenClosed: false);
      await h.controller.syncNow();
      await pumpEventQueue();
      expect(h.state.disabledHostIds, {1, 2});
      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationUnavailable,
      );
      expect(link.types, isNot(contains('push_register')));
      expect(link.types, isNot(contains('push_test_targeted')));

      await h.editHost(1, const HostNotificationPrefs());
      expect(await h.controller.sendTest(), PushTestOutcome.sent);
    });

    for (final change in [
      'missing row',
      'read failure',
      'disconnected',
      'opt-out',
    ]) {
      test('a test retry cannot switch aliases after $change', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        final peer = _FakeLink(connectionId: 11, hostId: 2);
        h.links.add(link);
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        link.commands.clear();
        link.testResults.add('not_registered');
        link.onTest = () {
          h.links.add(peer);
          if (change == 'missing row') h.hostIds = () => [2];
          if (change == 'read failure') h.hostSettingsFail = true;
          if (change == 'disconnected') h.links.remove(link);
          if (change == 'opt-out') {
            h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
          }
        };
        expect(
          await h.controller.sendTest(),
          change == 'disconnected' || change == 'opt-out'
              ? PushTestOutcome.registrationChanged
              : PushTestOutcome.registrationUnavailable,
        );
        expect(
          link.types.where((type) => type == 'push_test_targeted'),
          hasLength(1),
        );
        expect(link.types, isNot(contains('push_register')));
        expect(peer.types, isNot(contains('push_test_targeted')));
      });
    }

    test('test delivery rechecks saved opt-outs before retrying', () async {
      final link = _FakeLink(connectionId: 10, hostId: 1);
      h.links.add(link);
      await h.start();
      await h.controller.enable();
      await h.controller.syncNow();
      link.commands.clear();
      link.testResults.add('not_registered');
      link.onTest = () {
        h.hostPrefs[1] = const HostNotificationPrefs(pushWhenClosed: false);
      };

      expect(
        await h.controller.sendTest(),
        PushTestOutcome.registrationChanged,
      );
      await pumpEventQueue();
      expect(
        link.types.where((type) => type == 'push_test_targeted'),
        hasLength(1),
      );
      expect(link.types, isNot(contains('push_register')));
      expect(link.types, contains('push_unregister'));
    });

    test(
      'unreadable preferences cannot authorize a new registration or test',
      () async {
        await h.start();
        await h.controller.enable();
        await h.controller.syncNow();
        h.hostSettingsFail = true;
        final link = _FakeLink(connectionId: 10, hostId: 1);
        h.links.add(link);
        expect(
          await h.controller.sendTest(),
          PushTestOutcome.registrationUnavailable,
        );
        expect(link.types, isNot(contains('push_register')));
        expect(link.types, isNot(contains('push_test_targeted')));
        h.hostSettingsFail = false;
        expect(await h.controller.sendTest(), PushTestOutcome.sent);
        expect(
          link.types,
          containsAllInOrder(['push_register', 'push_test_targeted']),
        );
      },
    );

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

      test('a notification the app raised is reported to its host until '
          'acknowledged', () async {
        final link = _FakeLink(connectionId: 10, hostId: 1);
        final other = _FakeLink(connectionId: 11, hostId: 2);
        h.links.addAll([link, other]);
        h.alertListeners.addAll([10, 11]);
        void raise(String event) => LocalNotificationService.raised.add((
          hostId: 1,
          connectionId: 10,
          sessionName: link.sessionName,
          events: [event],
        ));
        await h.start();
        await h.controller.enable();
        h.controller.reportVisibility(foreground: true, viewedHostId: 1);
        await h.controller.syncNow();
        link.commands.clear();
        raise('alert:@1');
        await pumpEventQueue();
        expect(link.commands, isEmpty, reason: 'The host defers nothing.');

        h.controller.reportVisibility(foreground: false);
        await h.controller.syncNow();
        expect(lastPresence(link), isNot(contains('raised')));
        raise('alert:@2');
        await pumpEventQueue();
        expect(lastPresence(link)['raised'], {'alert:@2': 0});
        expect(lastPresence(other), isNot(contains('raised')));
        await h.controller.syncNow();
        expect(lastPresence(link), isNot(contains('raised')));

        link.presenceFails = true;
        raise('alert:@3');
        await pumpEventQueue();
        h.now = h.now.add(const Duration(seconds: 2));
        raise('alert:@4');
        await pumpEventQueue();
        h.now = h.now.add(const Duration(seconds: 3));
        link.presenceFails = false;
        await h.controller.syncNow();
        expect(lastPresence(link)['raised'], {
          'alert:@3': 5000,
          'alert:@4': 3000,
        }, reason: 'A retry tells when each was raised, not when it is sent.');
        await h.controller.syncNow();
        expect(lastPresence(link), isNot(contains('raised')));

        // Also once the app shows something else than this host.
        link.presenceFails = true;
        raise('alert:@5');
        await pumpEventQueue();
        h.controller.reportVisibility(foreground: true);
        await h.controller.syncNow();
        expect(lastPresence(link)['local'], isFalse);
        link.presenceFails = false;
        await h.controller.syncNow();
        expect(lastPresence(link)['raised'], {'alert:@5': 0});
        link.commands.clear();
        await h.controller.syncNow();
        expect(link.commands, isEmpty);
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
          final gateway = h.gateway..ticketGate = gate;
          await h.settings.setBool(
            'push_notifications_token_delete_pending',
            value: true,
          );
          // The retry at start fails, so the deletion is still pending.
          gateway.deleteError = Exception('offline');
          await h.start();
          gateway
            ..deleteError = null
            ..calls.clear();
          final enabling = h.controller.enable();
          await pumpEventQueue();
          expect(gateway.calls, contains('register'));
          // A heartbeat during the opt-in must not delete the new registration.
          h.now = h.now.add(pushRegistrationRetryMax);
          await h.controller.syncNow();
          await pumpEventQueue();
          gate.complete();
          await enabling;
          await h.controller.syncNow();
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
            await h.settings.getBool('push_notifications_token_delete_pending'),
            isFalse,
          );
          expect(h.state.enabled, isTrue);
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
          await h.telemetry.setCollectionEnabled(enabled: true);

          expect(
            await h.controller.enable(),
            PushSetupFailure.tokenUnavailable,
          );
          expect(
            h.analytics.events.single.parameters['outcome'],
            'cleanup_pending',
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

      test(
        'a delayed B echo cannot hide a rotation to C during renewal',
        () async {
          await h.start();
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway
            ..ticketGate = gate
            ..fid = 'fid-b'
            ..registered.add('fid-b');
          await pumpEventQueue();
          expect(h.gateway.registrations.last['fid'], 'fid-b');
          h.gateway
            ..fid = 'fid-c'
            ..registered.add('fid-c')
            ..registered.add('fid-b');
          await pumpEventQueue();
          gate.complete();
          await pumpEventQueue();
          expect(h.gateway.registrations.map((r) => r['fid']), [
            _fid,
            'fid-b',
            'fid-c',
          ]);
        },
      );

      for (final (event, callback, resume) in [
        ('callback', true, false),
        ('resume', false, true),
        ('callback and resume', true, true),
        ('duplicate callback', false, false),
      ]) {
        test('FID $event during attestation is reconciled once', () async {
          await h.start();
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway
            ..ticketGate = gate
            ..fid = 'fid-b'
            ..registered.add('fid-b');
          await pumpEventQueue();
          expect(h.gateway.registrations.last['fid'], 'fid-b');

          // FCM may repeat the registration being sealed or report a new one.
          h.gateway.registered.add('fid-b');
          if (callback || resume) h.gateway.fid = 'fid-c';
          if (callback) h.gateway.registered.add('fid-c');
          if (resume) {
            h.controller
              ..reportVisibility(foreground: false)
              ..reportVisibility(foreground: true);
          }
          await pumpEventQueue();
          gate.complete();
          await pumpEventQueue();
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations.map((r) => r['fid']), [
            _fid,
            'fid-b',
            if (callback || resume) 'fid-c',
          ]);
        });
      }

      test('correcting a fast clock cannot stall renewal retries', () async {
        await h.start();
        await h.controller.enable();
        h.now = h.now.add(const Duration(days: 1));
        h.gateway
          ..registerError = const PushSetupException(
            PushSetupFailure.appCheckFailed,
          )
          ..fid = 'fid-b'
          ..registered.add('fid-b');
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));
        h.gateway.registerError = null;
        h.now = h.now.subtract(const Duration(days: 1));
        await h.controller.syncNow();
        await pumpEventQueue();
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(3));
      });

      test('an overdue ticket waits after failure even on resume', () async {
        await h.start();
        await h.controller.enable();
        h.gateway.registerError = const PushSetupException(
          PushSetupFailure.appCheckFailed,
        );
        h.now = h.now.add(pushTicketRefreshAge);
        await h.restart();
        expect(h.gateway.registrations, hasLength(2));

        h.controller
          ..reportVisibility(foreground: false)
          ..reportVisibility(foreground: true);
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));

        // Opting out and back in clears the old renewal delay.
        await h.controller.disable();
        h.gateway.registerError = null;
        expect(await h.controller.enable(), isNull);
        h.gateway
          ..fid = 'fid-new'
          ..registered.add('fid-new');
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(4));
      });

      test(
        'a duplicate refusal during repair does not tear down FCM twice',
        () async {
          await h.start();
          await h.controller.enable();
          final gate = Completer<void>();
          h.gateway.ticketGate = gate;
          final link = _FakeLink(connectionId: 10, hostId: 1)
            ..registerResult = 'token_unregistered'
            ..testResult = 'unregistered';
          h.links.add(link);
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(2));
          expect(
            await h.controller.sendTest(),
            PushTestOutcome.registrationRejected,
          );
          gate.complete();
          await pumpEventQueue();
          expect(h.state.registeredHostIds, {1});
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(
            h.gateway.calls.where((c) => c == 'unregisterInstallation'),
            hasLength(1),
          );
          expect(h.gateway.registrations, hasLength(2));
        },
      );

      test(
        'resume can retry FCM sooner when no attestation was attempted',
        () async {
          await h.start();
          await h.controller.enable();
          h.gateway
            ..fid = null
            ..registered.add('fid-b');
          await pumpEventQueue();
          h.now = h.now.add(pushRegistrationRetryInterval);
          await h.controller.syncNow();
          await pumpEventQueue();
          h.gateway.fid = 'fid-b';
          h.now = h.now.add(pushRegistrationRetryInterval);
          await h.controller.syncNow();
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(1));
          h.controller
            ..reportVisibility(foreground: false)
            ..reportVisibility(foreground: true);
          await pumpEventQueue();
          expect(h.gateway.registrations, hasLength(2));
        },
      );

      test('a ticket retry keeps a repaired FCM registration', () async {
        await h.start();
        await h.controller.enable();
        h.gateway.registerError = const PushSetupException(
          PushSetupFailure.appCheckFailed,
        );
        h.links.add(
          _FakeLink(connectionId: 10, hostId: 1)
            ..registerResult = 'token_unregistered',
        );
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));

        h.gateway.registerError = null;
        h.links.single.testResult = 'unregistered';
        expect(
          await h.controller.sendTest(),
          PushTestOutcome.registrationRejected,
        );
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(2));
        h.now = h.now.add(pushRegistrationRetryInterval);
        await h.controller.syncNow();
        await pumpEventQueue();
        expect(h.gateway.registrations, hasLength(3));
        expect(
          h.gateway.calls.where((c) => c == 'unregisterInstallation'),
          hasLength(1),
        );
        expect(h.state.registeredHostIds, {1});
      });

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
          // Both resume checks and FCM callbacks used to force a retry,
          // bypassing the delay a heartbeat alone would respect.
          h.controller
            ..reportVisibility(foreground: false)
            ..reportVisibility(foreground: true);
          h.gateway.registered.add('fid-rotated');
          await h.controller.syncNow();
          await pumpEventQueue();
        }

        await after(Duration.zero);
        expect(attempts(), 1);
        await after(pushRegistrationRetryInterval);
        expect(attempts(), 2);
        // The next wait is twice as long.
        h.gateway.registerError = null;
        await after(pushRegistrationRetryInterval);
        expect(attempts(), 2);
        await after(pushRegistrationRetryInterval);
        expect(attempts(), 3);

        // Success clears the delay for a new rotation.
        h.gateway
          ..fid = 'fid-new'
          ..registered.add('fid-new');
        await pumpEventQueue();
        expect(h.gateway.registrations.last['fid'], 'fid-new');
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
          const PushNavigationTarget(
            hostId: 2,
            kind: PushEventKind.permission,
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

    test('schedules sync and registers when MonkeyMux metadata attaches after connect', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const backgroundChannel = MethodChannel(
        'xyz.depollsoft.monkeyssh/background_ssh',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(backgroundChannel, (_) async => null);
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(backgroundChannel, null),
      );

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hostRepo = _MockHostRepository();
      final keyRepo = _MockKeyRepository();
      final knownHostsRepo = _MockKnownHostsRepository();
      when(() => hostRepo.getById(any())).thenAnswer((_) async => null);
      final sshService = _FakePushSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        knownHostsRepository: knownHostsRepo,
      );
      final monkeyMux = _RecordingMonkeyMuxService();
      final gateway = _FakeGateway();
      addTearDown(gateway.close);
      final secrets = _MemorySecretStore();
      final hostChanges = StreamController<void>.broadcast();
      addTearDown(hostChanges.close);
      final settings = SettingsService(db);
      final logger = RecordingDiagnosticsLogger();
      final analytics = FakeTelemetryAnalyticsClient();
      final telemetry = TelemetryService(
        status: TelemetryServiceStatus.ready,
        collectionEnabled: false,
        diagnosticsLogger: logger,
        analyticsClient: analytics,
        crashReporter: FakeTelemetryCrashReporter(),
      );
      final context = _MemoryContextStore();

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hostRepositoryProvider.overrideWithValue(hostRepo),
          keyRepositoryProvider.overrideWithValue(keyRepo),
          knownHostsRepositoryProvider.overrideWithValue(knownHostsRepo),
          sshServiceProvider.overrideWithValue(sshService),
          monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
          pushNotificationsAvailableProvider.overrideWithValue(true),
          pushMessagingGatewayProvider.overrideWithValue(gateway),
          pushDeviceStoreProvider.overrideWithValue(
            PushDeviceStore(secrets: secrets),
          ),
          settingsServiceProvider.overrideWithValue(settings),
          diagnosticsLoggerProvider.overrideWithValue(logger),
          telemetryServiceProvider.overrideWithValue(telemetry),
          pushHostIdsProvider.overrideWithValue(() async => [2]),
          pushHostSettingsProvider.overrideWithValue(
            () async => {
              2: (sessionName: null, prefs: const HostNotificationPrefs()),
            },
          ),
          pushHostPushWriterProvider.overrideWithValue(
            (hostId, {required enabled}) async {},
          ),
          pushHostChangesProvider.overrideWithValue(() => hostChanges.stream),
          pushTerminalNotificationsEnabledProvider.overrideWithValue(
            () => true,
          ),
          pushNotificationChannelInstallerProvider.overrideWithValue(
            () async {},
          ),
          pushNotificationContextStoreProvider.overrideWithValue(context),
          pushHostLabelsProvider.overrideWithValue(() async => {2: 'host-2'}),
          pushClockProvider.overrideWithValue(
            () => DateTime.utc(2026, 10, 9, 12),
          ),
          pushLocalPresenceSupportedProvider.overrideWithValue(true),
          pushLocalAlertListenerProvider.overrideWithValue((_) => false),
          pushLocalBridgesProvider.overrideWithValue((_) => const <String>[]),
        ],
      );
      addTearDown(container.dispose);

      Timer? heartbeat;
      await runZoned(
        () async {
          final sessions = container.read(activeSessionsProvider.notifier);
          final connected = await sessions.connect(2, forceNew: true);
          final session = sessions.getSession(connected.connectionId!)!;
          expect(session.remoteMuxBackend, isNull);
          expect(session.remoteMuxSessionName, isNull);

          // Start controller and enable push: initial sync sees 0 links and
          // stops the heartbeat.
          container.read(pushNotificationControllerProvider);
          await pumpEventQueue();
          await container
              .read(pushNotificationControllerProvider.notifier)
              .enable();
          await pumpEventQueue();

          expect(monkeyMux.calls, isEmpty);
          expect(heartbeat?.isActive ?? false, isFalse);

          // MonkeyMux detection finishes later with no lifecycle or
          // navigation event.
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          await pumpEventQueue();

          expect(
            monkeyMux.calls.map((c) => (c.sessionName, c.type)),
            contains(('work', 'push_register')),
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == pushPresenceHeartbeatInterval ||
                duration == pushPresenceSlowHeartbeatInterval) {
              heartbeat = timer;
            }
            return timer;
          },
        ),
      );
    });
  });
}
