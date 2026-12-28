// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/open_hosts_restore_controller.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/app_review_demo_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../helpers/mocks.dart';

class _TestAuthStateNotifier extends AuthStateNotifier {
  _TestAuthStateNotifier(this._initial);

  final AuthState _initial;

  @override
  AuthState build() => _initial;

  AuthState get authState => state;
  set authState(AuthState next) => state = next;
}

class _MockMonetizationService extends Mock implements MonetizationService {}

class _ConnectCall {
  _ConnectCall({
    required this.hostId,
    required this.forceNew,
    required this.allowInteractivePrompts,
    required this.cancellationToken,
  });

  final int hostId;
  final bool forceNew;
  final bool allowInteractivePrompts;
  final SshConnectionCancellationToken? cancellationToken;
}

class _FailingDeleteSettingsService extends SettingsService {
  _FailingDeleteSettingsService(super.db);

  bool failOpenHostsDelete = false;

  @override
  Future<void> delete(String key) async {
    if (failOpenHostsDelete && key == SettingKeys.openHostsRestore) {
      throw StateError('Disk full');
    }
    await super.delete(key);
  }
}

class _FakeActiveSessionsNotifier extends ActiveSessionsNotifier {
  _FakeActiveSessionsNotifier({this.onConnect});

  final Future<SshConnectionResult> Function(
    int hostId,
    SshConnectionCancellationToken? token,
  )?
  onConnect;

  final Set<void Function(ActiveSessionLifecycleEvent)> _listeners = {};
  final List<_ConnectCall> connectCalls = [];
  final Set<int> clearedAttempts = {};
  final Map<int, Set<int>> _connectionsByHost = {};
  final Set<int> _heldConnections = {};
  final Map<int, Object> _owners = {};
  final Map<int, ConnectionAttemptStatus> _attempts = {};
  final Set<int> _inFlightHostIds = {};
  int _nextConnectionId = 1;

  @override
  bool isForwardingHeldForConnection(int hostId, int connectionId) =>
      _heldConnections.contains(connectionId);

  void releaseHold(int hostId, int connectionId) {
    _heldConnections.remove(connectionId);
    _emit(ActiveSessionForwardingHoldReleasedEvent(hostId: hostId));
  }

  @override
  VoidCallback addLifecycleListener(
    void Function(ActiveSessionLifecycleEvent) listener,
  ) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void _emit(ActiveSessionLifecycleEvent event) {
    for (final listener in _listeners.toList(growable: false)) {
      listener(event);
    }
  }

  @override
  Map<int, SshConnectionState> build() {
    ref.onDispose(_listeners.clear);
    return {};
  }

  @override
  bool isHostRouteInUse(int hostId) =>
      _inFlightHostIds.contains(hostId) ||
      (_connectionsByHost[hostId]?.isNotEmpty ?? false);

  @override
  Object? connectionProgressOwner(int hostId) => _owners[hostId];

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) =>
      _attempts[hostId];

  @override
  void clearConnectionAttempt(int hostId) {
    clearedAttempts.add(hostId);
    _owners.remove(hostId);
    _attempts.remove(hostId);
    _emit(ActiveSessionAttemptSettledEvent(hostId: hostId));
  }

  void setInProgressAttempt(int hostId) {
    _attempts[hostId] = ConnectionAttemptStatus(
      hostId: hostId,
      state: SshConnectionState.connecting,
      latestMessage: 'Reconnecting…',
      logLines: const ['Reconnecting…'],
    );
  }

  void failInProgressAttempt(int hostId) {
    _attempts[hostId] = ConnectionAttemptStatus(
      hostId: hostId,
      state: SshConnectionState.error,
      latestMessage: 'Connection failed',
      logLines: const ['Connection failed'],
    );
    _emit(ActiveSessionAttemptSettledEvent(hostId: hostId));
  }

  void simulateManualAttemptStarted(int hostId) {
    final owner = Object();
    _owners[hostId] = owner;
    _emit(ActiveSessionAttemptStartedEvent(hostId: hostId, owner: owner));
  }

  int simulateConnect(
    int hostId, {
    bool isDemo = false,
    String? hostIdentity,
    String? projectIdentity,
    bool forwardingHeld = false,
  }) {
    final connectionId = _nextConnectionId++;
    _connectionsByHost.putIfAbsent(hostId, () => <int>{}).add(connectionId);
    if (forwardingHeld) {
      _heldConnections.add(connectionId);
    }
    state = {...state, connectionId: SshConnectionState.connected};
    _emit(
      ActiveSessionConnectedEvent(
        hostId: hostId,
        connectionId: connectionId,
        isDemo: isDemo,
        hostIdentity: hostIdentity,
        projectIdentity: projectIdentity,
        forwardingHeld: forwardingHeld,
      ),
    );
    return connectionId;
  }

  void simulateDisconnect(
    int hostId,
    int connectionId, {
    required bool explicit,
  }) {
    final ids = _connectionsByHost[hostId];
    ids?.remove(connectionId);
    if (ids != null && ids.isEmpty) {
      _connectionsByHost.remove(hostId);
    }
    state = {...state}..remove(connectionId);
    _emit(
      ActiveSessionDisconnectedEvent(
        hostId: hostId,
        connectionId: connectionId,
        explicit: explicit,
      ),
    );
  }

  void simulateDisconnectAll() {
    _connectionsByHost.clear();
    state = {};
    _emit(const ActiveSessionsClearedEvent());
  }

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    connectCalls.add(
      _ConnectCall(
        hostId: hostId,
        forceNew: forceNew,
        allowInteractivePrompts:
            cancellationToken?.allowInteractivePrompts ?? true,
        cancellationToken: cancellationToken,
      ),
    );
    final owner = Object();
    _owners[hostId] = owner;
    _inFlightHostIds.add(hostId);
    _emit(ActiveSessionAttemptStartedEvent(hostId: hostId, owner: owner));
    try {
      final result = onConnect != null
          ? await onConnect!(hostId, cancellationToken)
          : SshConnectionResult(
              success: true,
              connectionId: simulateConnect(hostId),
            );
      if (result.success &&
          result.connectionId != null &&
          !state.containsKey(result.connectionId)) {
        _connectionsByHost
            .putIfAbsent(hostId, () => <int>{})
            .add(result.connectionId!);
        state = {...state, result.connectionId!: SshConnectionState.connected};
        _emit(
          ActiveSessionConnectedEvent(
            hostId: hostId,
            connectionId: result.connectionId!,
            isDemo: false,
          ),
        );
      }
      return result;
    } finally {
      _inFlightHostIds.remove(hostId);
    }
  }
}

/// How a fake server answers.
typedef _ServerBehavior = ({Duration? opensAfter, Duration? handshake});

const _silentServer = (opensAfter: null, handshake: null);
const _reachableServer = (
  opensAfter: Duration(milliseconds: 50),
  handshake: Duration(milliseconds: 250),
);

/// Stands for a socket as well as for a tunnel through a jump host.
class _LabSocket implements SSHForwardChannel, HostKeySource {
  _LabSocket(this.hostname);

  final String hostname;
  bool destroyed = false;

  @override
  Future<Uint8List> get hostKeyBytes async => _labHostKey;

  @override
  void destroy() => destroyed = true;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _labHostKey = Uint8List.fromList([
  0, 0, 0, 11, ...'ssh-ed25519'.codeUnits, //
  0, 0, 0, 32, ...List<int>.filled(32, 0x45),
]);

/// The real [SshService] in front of servers that answer as told, for a clock
/// that a test moves itself.
class _RestoreLab {
  _RestoreLab(this.async, this.db, this.hostRepo) {
    service = SshService(
      hostRepository: hostRepo,
      knownHostsRepository: KnownHostsRepository(db),
      socketConnector: (hostname, port, {timeout}) =>
          _open(hostname).timeout(timeout!),
      clientFactory: _createClient,
    );
  }

  final FakeAsync async;
  final AppDatabase db;
  final HostRepository hostRepo;
  late final SshService service;

  final _servers = <String, _ServerBehavior>{};
  final openings = <String, Duration>{};

  /// Connections a server drops once it has the password.
  final drops = <String, int>{};

  /// Sockets to each server on which nobody has signed in yet.
  final logins = <String, int>{};
  final mostLogins = <String, int>{};
  final sockets = <_LabSocket>[];
  final handshakes = <String, Duration>{};
  final connected = <String, Duration>{};
  int _handshaking = 0;
  int mostHandshakesAtOnce = 0;

  T wait<T>(Future<T> future) {
    late T result;
    var done = false;
    future.then((value) {
      result = value;
      done = true;
    }).ignore();
    for (var i = 0; !done && i < 100; i++) {
      async.elapse(Duration.zero);
    }
    if (!done) throw StateError('The future did not complete');
    return result;
  }

  Host addHost(
    String name, {
    _ServerBehavior server = _reachableServer,
    int? jumpHostId,
    String? password,
  }) {
    final hostname = '$name.example.com';
    _servers[hostname] = server;
    wait(
      KnownHostsRepository(db).upsertTrustedHost(
        hostname: hostname,
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: formatSshHostKeyFingerprint(_labHostKey),
        encodedHostKey: base64.encode(_labHostKey),
        resetFirstSeen: true,
      ),
    );
    final id = wait(
      hostRepo.insert(
        HostsCompanion.insert(
          label: name,
          hostname: hostname,
          username: 'alice',
          jumpHostId: Value(jumpHostId),
          password: Value(password),
        ),
      ),
    );
    return wait(hostRepo.getById(id))!;
  }

  Future<_LabSocket> _open(String hostname) async {
    openings[hostname] = async.elapsed;
    final unfinished = logins[hostname] = (logins[hostname] ?? 0) + 1;
    if (unfinished > (mostLogins[hostname] ?? 0)) {
      mostLogins[hostname] = unfinished;
    }
    final opensAfter = _servers[hostname]!.opensAfter;
    await (opensAfter == null
        ? Completer<void>().future
        : Future<void>.delayed(opensAfter));
    final socket = _LabSocket(hostname);
    sockets.add(socket);
    return socket;
  }

  SSHClient _createClient(
    SSHSocket socket, {
    required String username,
    SSHHostkeyVerifyHandler? onVerifyHostKey,
    SSHPasswordRequestHandler? onPasswordRequest,
    SSHUserInfoRequestHandler? onUserInfoRequest,
    List<SSHKeyPair>? identities,
    Duration? keepAliveInterval,
  }) {
    final hostname = (socket as _LabSocket).hostname;
    handshakes[hostname] = async.elapsed;
    _handshaking++;
    if (_handshaking > mostHandshakesAtOnce) {
      mostHandshakesAtOnce = _handshaking;
    }
    final handshake = _servers[hostname]!.handshake;
    final authenticated =
        (handshake == null
                ? Completer<void>().future
                : Future<void>.delayed(handshake))
            .then((_) async {
              _handshaking--;
              logins[hostname] = logins[hostname]! - 1;
              final dropsLeft = drops[hostname] ?? 0;
              if (dropsLeft > 0) {
                drops[hostname] = dropsLeft - 1;
                await onPasswordRequest!();
                return Future.error(SSHAuthAbortError('Connection closed'));
              }
              connected[hostname] = async.elapsed;
            });
    final client = MockSshClient();
    when(client.close).thenAnswer((_) async {});
    when(() => client.isClosed).thenReturn(false);
    when(() => client.authenticated).thenAnswer((_) => authenticated);
    when(() => client.forwardLocal(any(), any()))
        .thenAnswer((call) => _open(call.positionalArguments.first as String));
    return client;
  }

  Future<SshConnectionResult> connect(
    int hostId,
    SshConnectionCancellationToken? token,
  ) => service.connectToHost(hostId, cancellationToken: token);
}

void registerOpenHostsRestoreControllerTests() {
  group('OpenHostsRestoreController', () {
    late AppDatabase db;
    late HostRepository hostRepo;
    late SettingsService settings;
    late _MockMonetizationService monetization;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      hostRepo = HostRepository(db, SecretEncryptionService.forTesting());
      settings = SettingsService(db);
      monetization = _MockMonetizationService();
      when(() => monetization.currentState)
          .thenReturn(MonetizationState.initial(debugUnlockAvailable: false));
    });

    tearDown(() async {
      await db.close();
    });

    Future<Host> insertHost({
      required String label,
      required String hostname,
      String username = 'alice',
      int port = 22,
      String? tags,
    }) async {
      final id = await hostRepo.insert(
        HostsCompanion.insert(
          label: label,
          hostname: hostname,
          username: username,
          port: Value(port),
          tags: Value(tags),
        ),
      );
      return (await hostRepo.getById(id))!;
    }

    ({
      ProviderContainer container,
      _FakeActiveSessionsNotifier sessions,
      _TestAuthStateNotifier auth,
      OpenHostsRestoreController controller,
    })
    createHarness({
      AuthState initialAuth = AuthState.notConfigured,
      SettingsService? settingsOverride,
      Future<SshConnectionResult> Function(
        int hostId,
        SshConnectionCancellationToken? token,
      )?
      onConnect,
    }) {
      late _FakeActiveSessionsNotifier sessions;
      late _TestAuthStateNotifier auth;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hostRepositoryProvider.overrideWithValue(hostRepo),
          settingsServiceProvider.overrideWithValue(
            settingsOverride ?? settings,
          ),
          monetizationServiceProvider.overrideWithValue(monetization),
          authStateProvider.overrideWith(
            () => auth = _TestAuthStateNotifier(initialAuth),
          ),
          activeSessionsProvider.overrideWith(
            () => sessions = _FakeActiveSessionsNotifier(onConnect: onConnect),
          ),
        ],
      );
      final controller = container.read(openHostsRestoreControllerProvider);
      return (
        container: container,
        sessions: sessions,
        auth: auth,
        controller: controller,
      );
    }

    test('project recovery keeps open siblings through a background drop and omits closed projects', () async {
      final host = await insertHost(label: 'Dev', hostname: 'dev.local');
      final first = createHarness();
      await first.controller.flushForTesting();
      String digest(String name) => projectRestoreIdentity(
        HostProject(name: name, directory: '/private/src/$name'),
        null,
      );
      int open(String name) => first.sessions.simulateConnect(
        host.id,
        hostIdentity: openHostRestoreIdentity(host),
        projectIdentity: digest(name),
      );
      final app = open('website');
      final api = open('backend');
      final closed = open('mobile');
      first.sessions.simulateDisconnect(host.id, closed, explicit: true);
      await first.controller.flushForTesting();
      first.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
      first.sessions.simulateDisconnect(host.id, app, explicit: false);
      await first.controller.flushForTesting();
      first.sessions.simulateDisconnect(host.id, api, explicit: false);
      await first.controller.flushForTesting();
      final stored = await settings.getString(SettingKeys.openHostsRestore);
      expect(stored, isNot(contains('/private')));
      expect(stored, isNot(contains('website')));
      expect(stored, isNot(contains('backend')));
      first.container.dispose();

      final second = createHarness();
      addTearDown(second.container.dispose);
      await second.controller.flushForTesting();
      final call = second.sessions.connectCalls.single;
      expect(call.allowInteractivePrompts, isFalse);
      expect(call.cancellationToken!.restoreProjects, {
        digest('website'),
        digest('backend'),
      });
    });

    test('persists connected hosts and reconnects them on cold launch after unexpected close', () async {
      final hostA = await insertHost(label: 'Prod', hostname: 'prod.local');
      final hostB = await insertHost(label: 'Dev', hostname: 'dev.local');

      final firstRun = createHarness();
      await firstRun.controller.flushForTesting();

      firstRun.sessions.simulateConnect(hostA.id);
      firstRun.sessions.simulateConnect(hostB.id);
      await firstRun.controller.flushForTesting();

      // Stored payload must not leak plaintext hostnames or labels.
      final rawStored = await settings.getString(SettingKeys.openHostsRestore);
      expect(rawStored, isNotNull);
      expect(rawStored, isNot(contains('prod.local')));
      expect(rawStored, isNot(contains('Prod')));

      // Simulate unexpected process kill (no explicit exit, no disconnect).
      firstRun.container.dispose();

      final secondRun = createHarness();
      addTearDown(secondRun.container.dispose);
      await secondRun.controller.flushForTesting();

      expect(
        secondRun.sessions.connectCalls.map((call) => call.hostId).toList(),
        [hostB.id, hostA.id],
      );
      for (final call in secondRun.sessions.connectCalls) {
        expect(call.forceNew, isFalse);
        expect(call.allowInteractivePrompts, isFalse);
      }
    });

    test('explicit disconnect removes a host only after its last connection closes', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      final hostB = await insertHost(label: 'B', hostname: 'b.local');

      final firstRun = createHarness();
      await firstRun.controller.flushForTesting();

      final a1 = firstRun.sessions.simulateConnect(hostA.id);
      final a2 = firstRun.sessions.simulateConnect(hostA.id);
      firstRun.sessions.simulateConnect(hostB.id);
      await firstRun.controller.flushForTesting();

      // Disconnecting one of two connections for hostA keeps hostA tracked.
      firstRun.sessions.simulateDisconnect(hostA.id, a1, explicit: true);
      await firstRun.controller.flushForTesting();
      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect(
        (stored!['hosts'] as List).map((e) => (e as Map)['id']),
        containsAll([hostA.id, hostB.id]),
      );

      // Disconnecting hostA's second connection removes hostA.
      firstRun.sessions.simulateDisconnect(hostA.id, a2, explicit: true);
      await firstRun.controller.flushForTesting();
      firstRun.container.dispose();

      final secondRun = createHarness();
      addTearDown(secondRun.container.dispose);
      await secondRun.controller.flushForTesting();

      expect(
        secondRun.sessions.connectCalls.map((call) => call.hostId).toList(),
        [hostB.id],
      );
    });

    test('explicit disconnectAll clears persisted hosts', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');

      final firstRun = createHarness();
      await firstRun.controller.flushForTesting();
      firstRun.sessions.simulateConnect(hostA.id);
      await firstRun.controller.flushForTesting();

      firstRun.sessions.simulateDisconnectAll();
      await firstRun.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      firstRun.container.dispose();

      final secondRun = createHarness();
      addTearDown(secondRun.container.dispose);
      await secondRun.controller.flushForTesting();
      expect(secondRun.sessions.connectCalls, isEmpty);
    });

    test('explicit app exit clears persisted hosts and skips reconnect on next launch', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');

      final firstRun = createHarness();
      await firstRun.controller.flushForTesting();
      firstRun.sessions.simulateConnect(hostA.id);
      await firstRun.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNotNull);

      await firstRun.controller.handleExplicitAppExit();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      firstRun.container.dispose();

      final secondRun = createHarness();
      addTearDown(secondRun.container.dispose);
      await secondRun.controller.flushForTesting();
      expect(secondRun.sessions.connectCalls, isEmpty);
    });

    test('non-Android AppLifecycleState.detached clears persisted hosts, and resume re-persists live hosts', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final hostA = await insertHost(label: 'A', hostname: 'a.local');

      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();
      run.sessions.simulateConnect(hostA.id);
      await run.controller.flushForTesting();

      run.controller.handleLifecycleStateChanged(AppLifecycleState.detached);
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);

      // If the same engine resumes later with the session still alive,
      // tracking resumes and re-persists the open host.
      run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
      await run.controller.flushForTesting();
      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostA.id,
      ]);
    });

    test('unexpected disconnect while backgrounded preserves host until resume settles', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      final hostB = await insertHost(label: 'B', hostname: 'b.local');

      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      final aId = run.sessions.simulateConnect(hostA.id);
      final bId = run.sessions.simulateConnect(hostB.id);
      await run.controller.flushForTesting();

      // Foreground unexpected disconnect removes hostA immediately.
      run.sessions.simulateDisconnect(hostA.id, aId, explicit: false);
      await run.controller.flushForTesting();
      var stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostB.id,
      ]);

      // Background unexpected disconnect keeps hostB persisted so an OS kill
      // before returning to foreground still reconnects it.
      run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
      run.sessions.simulateDisconnect(hostB.id, bId, explicit: false);
      await run.controller.flushForTesting();
      stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostB.id,
      ]);

      // Returning to foreground while an auto-reconnect attempt is in flight
      // keeps hostB; once no attempt is running, syncAfterResumeProbe prunes it.
      run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
      run.sessions.setInProgressAttempt(hostB.id);
      run.controller.syncAfterResumeProbe();
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNotNull);

      run.sessions.clearConnectionAttempt(hostB.id);
      run.controller.syncAfterResumeProbe();
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
    });

    test(
      'waits for app unlock before reconnecting and runs only once per process',
      () async {
        final hostA = await insertHost(label: 'A', hostname: 'a.local');
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': hostA.id, 'identity': openHostRestoreIdentity(hostA)},
          ],
        });

        final run = createHarness(initialAuth: AuthState.unknown);
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);

        run.auth.authState = AuthState.locked;
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);

        run.auth.authState = AuthState.unlocked;
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.map((call) => call.hostId), [
          hostA.id,
        ]);

        // Re-locking and unlocking later in the same run must not re-trigger.
        run.auth.authState = AuthState.locked;
        run.auth.authState = AuthState.unlocked;
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, hasLength(1));
      },
    );

    test('consumes snapshot before connecting so a failed host does not retry on future launches', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          {'id': hostA.id, 'identity': openHostRestoreIdentity(hostA)},
        ],
      });

      final run = createHarness(
        onConnect: (hostId, token) async =>
            const SshConnectionResult(success: false, error: 'Offline'),
      );
      await run.controller.flushForTesting();
      expect(run.sessions.connectCalls, hasLength(1));
      expect(run.sessions.clearedAttempts, contains(hostA.id));
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      run.container.dispose();

      final nextRun = createHarness();
      addTearDown(nextRun.container.dispose);
      await nextRun.controller.flushForTesting();
      expect(nextRun.sessions.connectCalls, isEmpty);
    });

    test('skips deleted hosts, identity-mismatched hosts, and App Review demo hosts', () async {
      final edited = await insertHost(label: 'Edited', hostname: 'old.local');
      final deleted = await insertHost(
        label: 'Deleted',
        hostname: 'gone.local',
      );
      final demo = await insertHost(
        label: '${AppReviewDemoService.demoHostLabelPrefix}Workspace',
        hostname: 'demo.local',
        tags: 'app-review,demo',
      );
      final valid = await insertHost(label: 'Valid', hostname: 'valid.local');

      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          {'id': edited.id, 'identity': openHostRestoreIdentity(edited)},
          {'id': deleted.id, 'identity': openHostRestoreIdentity(deleted)},
          {'id': demo.id, 'identity': openHostRestoreIdentity(demo)},
          {'id': valid.id, 'identity': openHostRestoreIdentity(valid)},
        ],
      });

      await hostRepo.update(edited.copyWith(hostname: 'new.local'));
      await hostRepo.delete(deleted.id);

      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      expect(run.sessions.connectCalls.map((call) => call.hostId).toList(), [
        valid.id,
      ]);

      // Demo connections are never persisted either.
      run.sessions.simulateConnect(demo.id, isDemo: true);
      await run.controller.flushForTesting();
      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        valid.id,
      ]);
    });

    test(
      'cancels in-flight restore when user manually connects to the same host',
      () async {
        final hostA = await insertHost(label: 'A', hostname: 'a.local');
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': hostA.id, 'identity': openHostRestoreIdentity(hostA)},
          ],
        });

        final connectStarted = Completer<void>();
        final releaseConnect = Completer<SshConnectionResult>();
        SshConnectionCancellationToken? restoreToken;

        final run = createHarness(
          onConnect: (hostId, token) {
            restoreToken = token;
            if (!connectStarted.isCompleted) connectStarted.complete();
            return releaseConnect.future;
          },
        );
        addTearDown(run.container.dispose);

        await connectStarted.future;
        expect(restoreToken, isNotNull);
        expect(restoreToken!.isCancelled, isFalse);

        // A newer manual attempt supersedes the startup restore attempt.
        run.sessions.simulateManualAttemptStarted(hostA.id);
        expect(restoreToken!.isCancelled, isTrue);

        releaseConnect.complete(const SshConnectionResult.userCancelled());
        await run.controller.flushForTesting();
        // Because the manual attempt now owns progress, startup restore must
        // not clear the manual attempt's status.
        expect(run.sessions.clearedAttempts, isNot(contains(hostA.id)));
      },
    );

    test('respects autoReconnectOpenHosts setting on startup and when toggled at runtime', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      await settings.setBool(SettingKeys.autoReconnectOpenHosts, value: false);
      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          {'id': hostA.id, 'identity': openHostRestoreIdentity(hostA)},
        ],
      });

      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      expect(run.sessions.connectCalls, isEmpty);
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);

      // Connecting while disabled does not persist.
      run.sessions.simulateConnect(hostA.id);
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);

      // Enabling at runtime immediately persists the already-connected host.
      await run.container
          .read(autoReconnectOpenHostsNotifierProvider.notifier)
          .setEnabled(enabled: true);
      await run.controller.flushForTesting();
      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostA.id,
      ]);

      // Disabling at runtime clears persisted hosts.
      await run.container
          .read(autoReconnectOpenHostsNotifierProvider.notifier)
          .setEnabled(enabled: false);
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
    });

    test('editing a connected host omits it instead of overwriting its persisted digest', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      final hostB = await insertHost(label: 'B', hostname: 'b.local');

      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      run.sessions.simulateConnect(
        hostA.id,
        hostIdentity: openHostRestoreIdentity(hostA),
      );
      await run.controller.flushForTesting();

      // Edit hostA while connected, then connect hostB to trigger another
      // persistence pass. HostA's edited endpoint was never connected, so it
      // must be omitted rather than saved under its new identity.
      await hostRepo.update(hostA.copyWith(hostname: 'edited-a.local'));
      run.sessions.simulateConnect(
        hostB.id,
        hostIdentity: openHostRestoreIdentity(hostB),
      );
      await run.controller.flushForTesting();

      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostB.id,
      ]);
    });

    test('revalidates queued hosts before connecting and passes expectedHostIdentity', () async {
      final hosts = [
        for (var i = 1; i <= 5; i++)
          await insertHost(label: 'Host $i', hostname: 'host$i.local'),
      ];
      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          for (final host in hosts)
            {'id': host.id, 'identity': openHostRestoreIdentity(host)},
        ],
      });

      final fourStarted = Completer<void>();
      final releaseFour = Completer<void>();
      var startedCount = 0;

      final run = createHarness(
        onConnect: (hostId, token) async {
          startedCount++;
          if (startedCount == 4 && !fourStarted.isCompleted) {
            fourStarted.complete();
          }
          if (startedCount <= 4) {
            await releaseFour.future;
          }
          return const SshConnectionResult(success: false, error: 'offline');
        },
      );
      addTearDown(run.container.dispose);

      await fourStarted.future;
      // Edit the 5th host while the 4 workers are occupied.
      await hostRepo.update(hosts[4].copyWith(hostname: 'changed5.local'));
      releaseFour.complete();
      await run.controller.flushForTesting();

      expect(run.sessions.connectCalls.map((call) => call.hostId).toList(), [
        hosts[0].id,
        hosts[1].id,
        hosts[2].id,
        hosts[3].id,
      ]);
      for (var i = 0; i < 4; i++) {
        final token = run.sessions.connectCalls[i].cancellationToken!;
        expect(token.isAutoRestore, isTrue);
        expect(token.allowInteractivePrompts, isFalse);
        expect(token.expectedHostIdentity, openHostRestoreIdentity(hosts[i]));
      }
    });

    test(
      'prunes a background-dropped host when its foreground reconnect fails',
      () async {
        final hostA = await insertHost(label: 'A', hostname: 'a.local');
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();

        final aId = run.sessions.simulateConnect(
          hostA.id,
          hostIdentity: openHostRestoreIdentity(hostA),
        );
        await run.controller.flushForTesting();

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(hostA.id, aId, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        run.sessions.setInProgressAttempt(hostA.id);
        run.controller.syncAfterResumeProbe();
        await run.controller.flushForTesting();
        expect(
          await settings.getString(SettingKeys.openHostsRestore),
          isNotNull,
        );

        // Once the foreground reconnect settles in error, hostA must be pruned
        // immediately without waiting for another resume lifecycle event.
        run.sessions.failInProgressAttempt(hostA.id);
        await run.controller.flushForTesting();
        expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      },
    );

    test(
      'disconnectAll during startup restore cancels active and queued workers',
      () async {
        final hosts = [
          for (var i = 1; i <= 5; i++)
            await insertHost(label: 'Host $i', hostname: 'host$i.local'),
        ];
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            for (final host in hosts)
              {'id': host.id, 'identity': openHostRestoreIdentity(host)},
          ],
        });

        final fourStarted = Completer<void>();
        final releaseFour = Completer<void>();
        final activeTokens = <SshConnectionCancellationToken>[];

        final run = createHarness(
          onConnect: (hostId, token) async {
            if (token != null) activeTokens.add(token);
            if (activeTokens.length == 4 && !fourStarted.isCompleted) {
              fourStarted.complete();
            }
            await releaseFour.future;
            return const SshConnectionResult.userCancelled();
          },
        );
        addTearDown(run.container.dispose);

        await fourStarted.future;
        run.sessions.simulateDisconnectAll();
        expect(activeTokens.every((t) => t.isCancelled), isTrue);
        releaseFour.complete();
        await run.controller.flushForTesting();

        expect(run.sessions.connectCalls, hasLength(4));
        expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      },
    );

    test('disabling Reconnect open hosts stops queued workers beyond the concurrency limit', () async {
      final hosts = [
        for (var i = 1; i <= 5; i++)
          await insertHost(label: 'Host $i', hostname: 'host$i.local'),
      ];
      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          for (final host in hosts)
            {'id': host.id, 'identity': openHostRestoreIdentity(host)},
        ],
      });

      final fourStarted = Completer<void>();
      final releaseFour = Completer<void>();
      final activeTokens = <SshConnectionCancellationToken>[];

      final run = createHarness(
        onConnect: (hostId, token) async {
          if (token != null) activeTokens.add(token);
          if (activeTokens.length == 4 && !fourStarted.isCompleted) {
            fourStarted.complete();
          }
          await releaseFour.future;
          return const SshConnectionResult.userCancelled();
        },
      );
      addTearDown(run.container.dispose);

      await fourStarted.future;
      await run.container
          .read(autoReconnectOpenHostsNotifierProvider.notifier)
          .setEnabled(enabled: false);
      expect(activeTokens.every((t) => t.isCancelled), isTrue);
      releaseFour.complete();
      await run.controller.flushForTesting();

      expect(run.sessions.connectCalls, hasLength(4));
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
    });

    test('excludes hosts whose connections still hold a forwarding approval hold until released', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      final cId = run.sessions.simulateConnect(
        hostA.id,
        hostIdentity: openHostRestoreIdentity(hostA),
        forwardingHeld: true,
      );
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);

      run.sessions.releaseHold(hostA.id, cId);
      await run.controller.flushForTesting();
      final stored = await settings.getJson(SettingKeys.openHostsRestore);
      expect((stored!['hosts'] as List).map((e) => (e as Map)['id']), [
        hostA.id,
      ]);
    });

    test(
      'Android detached preserves persisted hosts until explicit app close',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final hostA = await insertHost(label: 'A', hostname: 'a.local');
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();

        run.sessions.simulateConnect(
          hostA.id,
          hostIdentity: openHostRestoreIdentity(hostA),
        );
        await run.controller.flushForTesting();

        run.controller.handleLifecycleStateChanged(AppLifecycleState.detached);
        await run.controller.flushForTesting();
        expect(
          await settings.getString(SettingKeys.openHostsRestore),
          isNotNull,
        );

        await run.controller.handleExplicitAppExit();
        expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      },
    );

    test('skips queued restore for a host the user manually connected and disconnected', () async {
      final hosts = [
        for (var i = 1; i <= 5; i++)
          await insertHost(label: 'Host $i', hostname: 'host$i.local'),
      ];
      await settings.setJson(SettingKeys.openHostsRestore, {
        'v': 1,
        'hosts': [
          for (final host in hosts)
            {'id': host.id, 'identity': openHostRestoreIdentity(host)},
        ],
      });

      final fourStarted = Completer<void>();
      final releaseFour = Completer<void>();
      var startedCount = 0;

      final run = createHarness(
        onConnect: (hostId, token) async {
          startedCount++;
          if (startedCount == 4 && !fourStarted.isCompleted) {
            fourStarted.complete();
          }
          if (startedCount <= 4) {
            await releaseFour.future;
          }
          return const SshConnectionResult(success: false, error: 'offline');
        },
      );
      addTearDown(run.container.dispose);

      await fourStarted.future;
      // User manually connects and explicitly disconnects the queued 5th host.
      run.sessions.simulateManualAttemptStarted(hosts[4].id);
      final manualId = run.sessions.simulateConnect(
        hosts[4].id,
        hostIdentity: openHostRestoreIdentity(hosts[4]),
      );
      run.sessions.simulateDisconnect(hosts[4].id, manualId, explicit: true);

      releaseFour.complete();
      await run.controller.flushForTesting();

      expect(run.sessions.connectCalls.map((call) => call.hostId).toList(), [
        hosts[0].id,
        hosts[1].id,
        hosts[2].id,
        hosts[3].id,
      ]);
    });

    test('disconnecting newer sibling revalidates snapshot against surviving connection', () async {
      final hostA = await insertHost(label: 'A', hostname: 'old-a.local');
      final run = createHarness();
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      final oldIdentity = openHostRestoreIdentity(hostA);
      run.sessions.simulateConnect(hostA.id, hostIdentity: oldIdentity);
      await run.controller.flushForTesting();

      final editedHost = hostA.copyWith(hostname: 'new-a.local');
      await hostRepo.update(editedHost);
      final newIdentity = openHostRestoreIdentity(editedHost);
      final newerId = run.sessions.simulateConnect(
        hostA.id,
        hostIdentity: newIdentity,
      );
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNotNull);

      // Explicitly disconnecting the newer connection leaves only the older
      // connection whose identity no longer matches the edited host row.
      run.sessions.simulateDisconnect(hostA.id, newerId, explicit: true);
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
    });

    test(
      'aborts startup restore if durable snapshot consumption fails',
      () async {
        final hostA = await insertHost(label: 'A', hostname: 'a.local');
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': hostA.id, 'identity': openHostRestoreIdentity(hostA)},
          ],
        });

        final failingSettings = _FailingDeleteSettingsService(db)
          ..failOpenHostsDelete = true;
        final run = createHarness(settingsOverride: failingSettings);
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();

        expect(run.sessions.connectCalls, isEmpty);
      },
    );

    group('with hosts that do not answer', () {
      /// Runs [body] on a fake clock, with the restore of [hosts] started.
      void restoring(
        List<Host> Function(_RestoreLab lab) addHosts,
        void Function(
          _RestoreLab lab,
          List<Host> hosts,
          ({
            ProviderContainer container,
            _FakeActiveSessionsNotifier sessions,
            _TestAuthStateNotifier auth,
            OpenHostsRestoreController controller,
          })
          run,
        )
        body,
      ) {
        fakeAsync((async) {
          final lab = _RestoreLab(async, db, hostRepo);
          final hosts = addHosts(lab);
          lab.wait(
            settings.setJson(SettingKeys.openHostsRestore, {
              'v': 1,
              'hosts': [
                for (final host in hosts)
                  {
                    'id': host.id,
                    'identity': computeOpenHostRestoreIdentity(host),
                  },
              ],
            }),
          );
          final run = createHarness(onConnect: lab.connect);
          body(lab, hosts, run);
          // Lets every attempt that is left run into its limit.
          async.elapse(const Duration(minutes: 5));
          run.container.dispose();
          async.elapse(const Duration(seconds: 1));
        });
      }

      List<Host> silentHosts(_RestoreLab lab, int count, {int from = 1}) => [
        for (var i = from; i < from + count; i++)
          lab.addHost('silent$i', server: _silentServer),
      ];

      List<int> started(_FakeActiveSessionsNotifier sessions) => [
        for (final call in sessions.connectCalls) call.hostId,
      ];

      for (final (silent, seconds) in [
        (0, 0),
        (3, 0),
        (4, 1),
        (8, 2),
        (15, 3),
      ]) {
        test(
          'reconnects a reachable host behind $silent of them after $seconds s',
          () {
            restoring(
              (lab) => [...silentHosts(lab, silent), lab.addHost('reachable')],
              (lab, hosts, run) {
                lab.async.elapse(Duration(seconds: seconds, milliseconds: 400));

                expect(lab.connected.keys, ['reachable.example.com']);
                expect(started(run.sessions), [
                  for (final host in hosts) host.id,
                ]);
              },
            );
          },
        );
      }

      test('gives every attempt its own full limit, once', () {
        restoring((lab) => [...silentHosts(lab, 6), lab.addHost('reachable')], (
          lab,
          hosts,
          run,
        ) {
          lab.async.elapse(const Duration(milliseconds: 29900));
          expect(run.sessions.clearedAttempts, isEmpty);
          lab.async.elapse(const Duration(milliseconds: 200));
          expect(run.sessions.clearedAttempts, {
            for (final host in hosts.take(4)) host.id,
          });
          lab.async.elapse(const Duration(seconds: 1));
          expect(run.sessions.clearedAttempts, {
            for (final host in hosts.take(6)) host.id,
          });
          lab.async.elapse(const Duration(minutes: 2));
          expect(started(run.sessions), [for (final host in hosts) host.id]);
        });
      });

      test(
        'shakes hands with four hosts at a time when every socket opens late',
        () {
          restoring(
            (lab) => [
              for (var i = 0; i < 16; i++)
                lab.addHost(
                  'slow$i',
                  server: (
                    opensAfter: const Duration(milliseconds: 1500),
                    handshake: const Duration(seconds: 5),
                  ),
                ),
            ],
            (lab, hosts, run) {
              lab.async.elapse(const Duration(seconds: 40));

              expect(lab.connected.keys, [
                for (final host in hosts) host.hostname,
              ]);
              expect(lab.mostHandshakesAtOnce, 4);
              // The first ones do not wait for those that started after them.
              for (final host in hosts.take(4)) {
                expect(
                  lab.handshakes[host.hostname]! - lab.openings[host.hostname]!,
                  lessThan(const Duration(milliseconds: 1600)),
                );
              }
            },
          );
        },
      );

      test(
        'keeps four places for hosts that open a socket but never sign in',
        () {
          restoring(
            (lab) => [
              for (var i = 0; i < 8; i++)
                lab.addHost(
                  'mute$i',
                  server: (
                    opensAfter: const Duration(milliseconds: 50),
                    handshake: null,
                  ),
                ),
            ],
            (lab, hosts, run) {
              lab.async.elapse(const Duration(seconds: 20));
              expect(run.sessions.connectCalls, hasLength(4));
            },
          );
        },
      );

      test('does not wait for tunnels that a jump host cannot open', () {
        late Host jump;
        restoring(
          (lab) {
            jump = lab.addHost('jump');
            return [
              for (var i = 0; i < 4; i++)
                lab.addHost(
                  'behind$i',
                  server: _silentServer,
                  jumpHostId: jump.id,
                ),
              lab.addHost('reachable', jumpHostId: jump.id),
            ];
          },
          (lab, hosts, run) {
            // The jump host answers after 300 ms and its tunnels stall for 1 s.
            lab.async.elapse(const Duration(milliseconds: 2000));
            expect(lab.connected, contains('reachable.example.com'));
            expect(lab.mostHandshakesAtOnce, 4);
          },
        );
      });

      test('signs in at most eight times at once to the same server', () {
        const outer = 'outer.example.com';
        const inner = 'inner1.example.com';
        _ServerBehavior opensAfter(int seconds) => (
          opensAfter: Duration(seconds: seconds),
          handshake: const Duration(milliseconds: 250),
        );
        restoring(
          (lab) {
            final outerId = lab
                .addHost('outer', server: opensAfter(10), password: 'secret')
                .id;
            lab.drops[outer] = 8;
            final [inner1, inner2] = [
              for (final name in ['inner1', 'inner2'])
                lab
                    .addHost(name, server: opensAfter(25), jumpHostId: outerId)
                    .id,
            ];
            return [
              for (var i = 0; i < 15; i++)
                lab.addHost('behind$i', jumpHostId: i < 2 ? inner2 : inner1),
              lab.addHost('reachable'),
            ];
          },
          (lab, hosts, run) {
            // Those that wait for their turn do not hold back a host elsewhere.
            lab.async.elapse(const Duration(milliseconds: 2400));
            expect(lab.connected.keys, ['reachable.example.com']);
            expect(lab.logins[outer], 8);

            // The server drops these eight, and they sign in again.
            lab.async.elapse(const Duration(minutes: 3));
            expect(lab.drops[outer], 0);
            expect(lab.mostLogins[outer], 8);
            expect(lab.mostLogins[inner], 8);
            expect(
              lab.connected.keys,
              containsAll([for (final host in hosts) host.hostname]),
            );
          },
        );
      });

      final cancels =
          <
            String,
            void Function(
              _RestoreLab lab,
              ({
                ProviderContainer container,
                _FakeActiveSessionsNotifier sessions,
                _TestAuthStateNotifier auth,
                OpenHostsRestoreController controller,
              })
              run,
            )
          >{
            'locking the app': (lab, run) =>
                run.auth.authState = AuthState.locked,
            'turning the setting off': (lab, run) => lab.wait(
              run.container
                  .read(autoReconnectOpenHostsNotifierProvider.notifier)
                  .setEnabled(enabled: false),
            ),
            'closing the app': (lab, run) =>
                lab.wait(run.controller.handleExplicitAppExit()),
            'disconnecting everything': (lab, run) =>
                run.sessions.simulateDisconnectAll(),
          };
      for (final MapEntry(key: action, value: cancel) in cancels.entries) {
        test('$action cancels attempts that gave up their place', () {
          restoring(
            (lab) => [
              ...silentHosts(lab, 2),
              // Holds an open socket until a handshake may start on it.
              for (var i = 0; i < 6; i++)
                lab.addHost(
                  'slow$i',
                  server: (
                    opensAfter: const Duration(milliseconds: 1500),
                    handshake: const Duration(seconds: 20),
                  ),
                ),
              ...silentHosts(lab, 4, from: 3),
            ],
            (lab, hosts, run) {
              lab.async.elapse(const Duration(milliseconds: 3200));
              expect(lab.handshakes, hasLength(4));
              expect(lab.sockets, hasLength(6));
              final attempts = run.sessions.connectCalls.length;
              expect(attempts, lessThan(hosts.length));

              cancel(lab, run);
              for (final call in run.sessions.connectCalls) {
                expect(call.cancellationToken!.isCancelled, isTrue);
              }
              lab.async.elapse(const Duration(milliseconds: 1));
              expect(
                lab.sockets.where((socket) => socket.destroyed),
                hasLength(6),
              );
              lab.async.elapse(const Duration(minutes: 2));
              expect(run.sessions.connectCalls, hasLength(attempts));
              expect(lab.handshakes, hasLength(4));
            },
          );
        });
      }

      test('skips a host edited, deleted or connected by hand behind them', () {
        restoring(
          (lab) => [
            ...silentHosts(lab, 5),
            for (final name in ['edited', 'deleted', 'manual', 'last'])
              lab.addHost(name),
          ],
          (lab, hosts, run) {
            final [_, second, _, _, _, edited, deleted, manual, last] = hosts;
            lab.async.elapse(const Duration(milliseconds: 500));
            lab
              ..wait(hostRepo.update(edited.copyWith(hostname: 'other.local')))
              ..wait(hostRepo.delete(deleted.id));
            run.sessions
              ..simulateManualAttemptStarted(manual.id)
              // Also takes over from an attempt that waits for its socket.
              ..simulateManualAttemptStarted(second.id);
            lab.async.elapse(const Duration(seconds: 3));

            expect(started(run.sessions), [
              for (final host in hosts.take(5)) host.id,
              last.id,
            ]);
            expect(lab.connected.keys, [last.hostname]);
            expect(
              [
                for (final call in run.sessions.connectCalls)
                  if (call.cancellationToken!.isCancelled) call.hostId,
              ],
              [second.id],
            );
          },
        );
      });
    });
  });
}
