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

/// Holds back the hosts that connect on launch until [gate] completes.
class _GatedHostRepository extends HostRepository {
  _GatedHostRepository(AppDatabase db)
    : super(db, SecretEncryptionService.forTesting());

  final reading = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<List<Host>> getConnectOnLaunchHosts() async {
    reading.complete();
    await gate.future;
    return super.getConnectOnLaunchHosts();
  }
}

class _SlowHostLookup extends HostRepository {
  _SlowHostLookup(AppDatabase db, this.hostId)
    : super(db, SecretEncryptionService.forTesting());

  final int hostId;
  final gate = Completer<void>();
  int reads = 0;
  bool block = false;

  @override
  Future<Host?> getById(int id) async {
    if (block && id == hostId && !gate.isCompleted) {
      reads++;
      await gate.future;
    }
    return super.getById(id);
  }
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

  /// One entry per attempt, as a manual one can start while a restore ends.
  final List<int> _inFlightHostIds = [];
  int _nextConnectionId = 1;

  final probes = <int, Completer<void>>{};

  @override
  Future<void> probeActiveSessionsOnResume({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    await Future.wait(probes.values.map((probe) => probe.future));
  }

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {
    expect(connectionId, isNull);
    await probes[hostId]?.future;
  }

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
  bool isConnecting(int hostId) => _inFlightHostIds.contains(hostId);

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

  /// An attempt that the user or a terminal makes.
  void simulateManualAttemptStarted(int hostId) {
    final owner = Object();
    _owners[hostId] = owner;
    _attempts.remove(hostId);
    _inFlightHostIds.add(hostId);
    _emit(ActiveSessionAttemptStartedEvent(hostId: hostId, owner: owner));
  }

  void simulateManualAttemptSettled(
    int hostId, {
    bool cancelled = false,
    bool refused = false,
    bool unreachable = false,
  }) {
    _inFlightHostIds.remove(hostId);
    _attempts[hostId] = ConnectionAttemptStatus(
      hostId: hostId,
      state: cancelled || refused || unreachable
          ? SshConnectionState.error
          : SshConnectionState.connected,
      latestMessage: 'Settled',
      logLines: const ['Settled'],
      cancelled: cancelled,
      unreachable: unreachable,
    );
    _emit(ActiveSessionAttemptSettledEvent(hostId: hostId));
  }

  @override
  void dismissLostConnection(int connectionId) =>
      _emit(ActiveSessionLossDismissedEvent(connectionId: connectionId));

  @override
  void dismissLostConnectionsOfHost(int hostId) =>
      _emit(ActiveSessionHostDismissedEvent(hostId: hostId));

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
      _emit(ActiveSessionAttemptSettledEvent(hostId: hostId));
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
    bool requirePostQuantum = false,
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
      bool connectOnLaunch = false,
    }) async {
      final id = await hostRepo.insert(
        HostsCompanion.insert(
          label: label,
          hostname: hostname,
          username: username,
          port: Value(port),
          tags: Value(tags),
          connectOnLaunch: Value(connectOnLaunch),
        ),
      );
      return (await hostRepo.getById(id))!;
    }

    Future<List<Object?>> storedHostIds() async => [
      for (final entry
          in (await settings.getJson(SettingKeys.openHostsRestore))!['hosts']
              as List)
        (entry as Map)['id'],
    ];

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

    test('unexpected disconnect while backgrounded keeps the host stored until it is back', () async {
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
      expect(await storedHostIds(), [hostB.id]);

      // Background unexpected disconnect keeps hostB persisted so an OS kill
      // before returning to foreground still reconnects it.
      run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
      run.sessions.simulateDisconnect(hostB.id, bId, explicit: false);
      await run.controller.flushForTesting();
      expect(await storedHostIds(), [hostB.id]);

      // Nothing starts before the connections have been checked.
      run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
      await run.controller.flushForTesting();
      expect(run.sessions.connectCalls, isEmpty);
      expect(await storedHostIds(), [hostB.id]);

      run.controller.settleAfterReturn();
      await run.controller.flushForTesting();
      expect(run.sessions.connectCalls.map((call) => call.hostId), [hostB.id]);
      expect(await storedHostIds(), [hostB.id]);
    });

    group('when the app returns from the background', () {
      Future<int> open(
        ({
          ProviderContainer container,
          _FakeActiveSessionsNotifier sessions,
          _TestAuthStateNotifier auth,
          OpenHostsRestoreController controller,
        })
        run,
        Host host, {
        String? project,
      }) async {
        final id = run.sessions.simulateConnect(
          host.id,
          hostIdentity: openHostRestoreIdentity(host),
          projectIdentity: project,
        );
        await run.controller.flushForTesting();
        return id;
      }

      test('restores both projects once their host is checked, before the other host', () async {
        final a = await insertHost(label: 'A', hostname: 'a.local');
        final b = await insertHost(label: 'B', hostname: 'b.local');
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final first = await open(run, a, project: '1' * 64);
        final second = await open(run, a, project: '2' * 64);
        final other = await open(run, b);
        final checks = run.sessions.probes;
        checks[a.id] = Completer<void>();
        checks[b.id] = Completer<void>();
        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(a.id, first, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        final probing = run.controller.probeOnReturn(() => true);
        await pumpEventQueue();
        expect(run.sessions.connectCalls, isEmpty);
        run.sessions.simulateDisconnect(a.id, second, explicit: false);
        checks[a.id]!.complete();
        await pumpEventQueue();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, hasLength(1));
        final call = run.sessions.connectCalls.single;
        expect(call.hostId, a.id);
        expect(call.cancellationToken!.restoreProjects, {'1' * 64, '2' * 64});
        expect(run.sessions.isAway, isTrue);

        run.sessions.simulateDisconnect(b.id, other, explicit: false);
        checks[b.id]!.complete();
        await probing;
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.map((call) => call.hostId), [
          a.id,
          b.id,
        ]);
        expect(run.sessions.isAway, isFalse);
      });

      test('the final check does not queue a second host lookup', () async {
        final a = await insertHost(label: 'A', hostname: 'a.local');
        final b = await insertHost(label: 'B', hostname: 'b.local');
        final repo = _SlowHostLookup(db, a.id);
        hostRepo = repo;
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final id = await open(run, a);
        await open(run, b);
        repo.block = true;
        final other = Completer<void>();
        run.sessions.probes[b.id] = other;
        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(a.id, id, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        final probing = run.controller.probeOnReturn(() => true);
        await pumpEventQueue();
        expect(repo.reads, 1);
        other.complete();
        await probing;
        run.controller.settleAfterReturn();
        expect(repo.reads, 1);
        repo.gate.complete();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.single.hostId, a.id);
      });

      for (final change in [
        'locked',
        'paused',
        'superseded',
        'replaced',
        'disabled',
      ]) {
        test('a host check does not start a reconnect when $change', () async {
          final a = await insertHost(label: 'A', hostname: 'a.local');
          final b = await insertHost(label: 'B', hostname: 'b.local');
          if (change == 'disabled') {
            await settings.setBool(
              SettingKeys.autoReconnectOpenHosts,
              value: false,
            );
          }
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          final id = await open(run, a);
          await open(run, b);
          final checks = run.sessions.probes;
          checks[a.id] = Completer<void>();
          checks[b.id] = Completer<void>();
          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          run.sessions.simulateDisconnect(a.id, id, explicit: false);
          run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
          var current = true;
          final probing = run.controller.probeOnReturn(() => current);
          if (change == 'locked') run.auth.authState = AuthState.locked;
          if (change == 'paused') {
            run.controller.handleLifecycleStateChanged(
              AppLifecycleState.paused,
            );
          }
          if (change == 'superseded') current = false;
          if (change == 'replaced') await open(run, a);
          checks[a.id]!.complete();
          await pumpEventQueue();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls, isEmpty);
          checks[b.id]!.complete();
          await probing;
          if (!current) return;
          run.controller.settleAfterReturn();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls, isEmpty);
          if (change == 'locked') {
            run.auth.authState = AuthState.unlocked;
            await run.controller.flushForTesting();
            expect(run.sessions.connectCalls.single.hostId, a.id);
          }
        });
      }

      test('reconnects what dropped, the last used host first', () async {
        final hosts = [
          for (final name in ['a', 'b', 'c'])
            await insertHost(label: name, hostname: '$name.local'),
        ];
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final ids = [for (final host in hosts) await open(run, host)];

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(hosts[0].id, ids[0], explicit: false);
        run.controller
          ..handleLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleLifecycleStateChanged(AppLifecycleState.resumed);
        // The probe finds that the system had closed this one's socket.
        run.sessions.simulateDisconnect(hosts[2].id, ids[2], explicit: false);
        await run.controller.probeOnReturn(() => true);
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();

        expect(run.sessions.connectCalls.map((call) => call.hostId), [
          hosts[2].id,
          hosts[0].id,
        ]);
        for (final call in run.sessions.connectCalls) {
          expect(call.allowInteractivePrompts, isFalse);
          expect(call.cancellationToken!.isAutoRestore, isTrue);
        }
        expect((await storedHostIds()).toSet(), {
          for (final host in hosts) host.id,
        });

        // Coming back again finds nothing to do.
        run.controller
          ..handleLifecycleStateChanged(AppLifecycleState.paused)
          ..handleLifecycleStateChanged(AppLifecycleState.resumed)
          ..settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, hasLength(2));
      });

      test('reconnects nothing when the setting is off', () async {
        final host = await insertHost(label: 'A', hostname: 'a.local');
        await settings.setBool(
          SettingKeys.autoReconnectOpenHosts,
          value: false,
        );
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final id = await open(run, host);

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(host.id, id, explicit: false);
        run.controller
          ..handleLifecycleStateChanged(AppLifecycleState.resumed)
          ..settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);

        // What was lost before does not come back when it is turned on.
        await run.container
            .read(autoReconnectOpenHostsNotifierProvider.notifier)
            .setEnabled(enabled: true);
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);
      });

      test('waits until the app is unlocked', () async {
        final host = await insertHost(label: 'A', hostname: 'a.local');
        final run = createHarness(initialAuth: AuthState.unlocked);
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final id = await open(run, host);

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(host.id, id, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        run.auth.authState = AuthState.locked;
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);

        run.auth.authState = AuthState.unlocked;
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.map((call) => call.hostId), [host.id]);
      });

      test('waits for the check of every return', () async {
        final host = await insertHost(label: 'A', hostname: 'a.local');
        final run = createHarness(initialAuth: AuthState.unlocked);
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final id = await open(run, host);

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(host.id, id, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        run.auth.authState = AuthState.locked;
        run.controller
          ..settleAfterReturn()
          ..handleLifecycleStateChanged(AppLifecycleState.paused)
          ..handleLifecycleStateChanged(AppLifecycleState.resumed);
        run.auth.authState = AuthState.unlocked;
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);

        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.map((call) => call.hostId), [host.id]);
      });

      for (final (label, order) in [
        ('only the new login drops', [1]),
        ('the new login drops last', [0, 1]),
        ('the old login drops last', [1, 0]),
      ]) {
        test('uses the new address of an edited host when $label', () async {
          final host = await insertHost(label: 'A', hostname: 'old.local');
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          final edited = host.copyWith(hostname: 'new.local');
          final ids = [await open(run, host)];
          await hostRepo.update(edited);
          ids.add(await open(run, edited));

          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          for (final index in order) {
            run.sessions.simulateDisconnect(
              host.id,
              ids[index],
              explicit: false,
            );
          }
          await run.controller.flushForTesting();
          final stored = await settings.getJson(SettingKeys.openHostsRestore);
          expect(
            ((stored!['hosts'] as List).single as Map)['identity'],
            openHostRestoreIdentity(edited),
          );
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          await run.controller.flushForTesting();
          expect(
            run
                .sessions
                .connectCalls
                .single
                .cancellationToken!
                .expectedHostIdentity,
            openHostRestoreIdentity(edited),
          );
        });
      }

      test('gives up when the server refuses a login by hand', () async {
        final host = await insertHost(label: 'A', hostname: 'a.local');
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final id = await open(run, host, project: '1' * 64);
        await open(run, host, project: '2' * 64);

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions.simulateDisconnect(host.id, id, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        run.sessions.simulateManualAttemptStarted(host.id);
        run.controller.settleAfterReturn();
        run.sessions.simulateManualAttemptSettled(host.id, refused: true);
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);
      });

      test(
        'forgets the lost projects of a host that the user closes',
        () async {
          final host = await insertHost(label: 'A', hostname: 'a.local');
          final other = await insertHost(label: 'B', hostname: 'b.local');
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          final lost = await open(run, host, project: '1' * 64);
          final left = await open(run, host, project: '2' * 64);
          final otherId = await open(run, other);

          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          run.sessions
            ..simulateDisconnect(host.id, lost, explicit: false)
            ..simulateDisconnect(other.id, otherId, explicit: false);
          run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
          run.sessions
            ..dismissLostConnectionsOfHost(host.id)
            ..simulateDisconnect(host.id, left, explicit: true);
          run.controller.settleAfterReturn();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls.map((call) => call.hostId), [
            other.id,
          ]);
          expect(await storedHostIds(), [other.id]);
        },
      );

      test(
        'leaves a connection to its open terminal until that closes',
        () async {
          final host = await insertHost(label: 'A', hostname: 'a.local');
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          final id = await open(run, host);
          final closeTerminal = run.container
              .read(openTerminalsProvider)
              .add(id);

          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          run.sessions.simulateDisconnect(host.id, id, explicit: false);
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls, isEmpty);

          // Going back to Home while the terminal reconnects cancels only the
          // attempt of the terminal.
          run.sessions.simulateManualAttemptStarted(host.id);
          closeTerminal();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls, isEmpty);
          run.sessions.simulateManualAttemptSettled(host.id, cancelled: true);
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls.map((call) => call.hostId), [
            host.id,
          ]);
        },
      );

      test('does not bring back what the user gave up on', () async {
        final dismissed = await insertHost(label: 'A', hostname: 'a.local');
        final cancelled = await insertHost(label: 'B', hostname: 'b.local');
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        final dismissedId = await open(run, dismissed);
        final cancelledId = await open(run, cancelled);
        final closeTerminal = run.container
            .read(openTerminalsProvider)
            .add(dismissedId);

        run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
        run.sessions
          ..simulateDisconnect(dismissed.id, dismissedId, explicit: false)
          ..simulateDisconnect(cancelled.id, cancelledId, explicit: false);
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        // Disconnect in the terminal, and Cancel in the progress dialog.
        run.sessions
          ..dismissLostConnection(dismissedId)
          ..simulateManualAttemptStarted(cancelled.id)
          ..simulateManualAttemptSettled(cancelled.id, cancelled: true);
        closeTerminal();
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls, isEmpty);
        expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      });

      test(
        'brings back the other projects after the terminal of one',
        () async {
          final host = await insertHost(label: 'A', hostname: 'a.local');
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          final digests = [
            for (final digit in ['1', '2', '3']) digit * 64,
          ];
          final ids = [
            for (final digest in digests)
              await open(run, host, project: digest),
          ];
          run.container.read(openTerminalsProvider).add(ids[0]);

          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          for (final id in ids) {
            run.sessions.simulateDisconnect(host.id, id, explicit: false);
          }
          run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
          run.sessions.simulateManualAttemptStarted(host.id);
          run.controller.settleAfterReturn();
          await run.controller.flushForTesting();
          expect(run.sessions.connectCalls, isEmpty);

          await open(run, host, project: digests[0]);
          run.sessions.simulateManualAttemptSettled(host.id);
          await run.controller.flushForTesting();
          final token = run.sessions.connectCalls.single.cancellationToken!;
          expect(token.restoreProjects, {digests[1], digests[2]});
        },
      );
    });

    group('with a host that cannot be reached', () {
      const unreachable = SshConnectionResult(
        success: false,
        error: 'Connection failed: Network is unreachable',
        unreachable: true,
      );

      /// Runs [body] on a fake clock. Collects the seconds between attempts.
      void retrying(
        void Function(
          FakeAsync async,
          Host host,
          List<int> attempts,
          ({
            ProviderContainer container,
            _FakeActiveSessionsNotifier sessions,
            _TestAuthStateNotifier auth,
            OpenHostsRestoreController controller,
          })
          run,
        )
        body, {
        SshConnectionResult result = unreachable,
      }) {
        fakeAsync((async) {
          final lab = _RestoreLab(async, db, hostRepo);
          final host = lab.addHost('a');
          final attempts = <int>[];
          final run = createHarness(
            onConnect: (_, _) async {
              attempts.add(async.elapsed.inSeconds);
              return result;
            },
          );
          async.elapse(Duration.zero);
          final id = run.sessions.simulateConnect(
            host.id,
            hostIdentity: openHostRestoreIdentity(host),
          );
          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          run.sessions.simulateDisconnect(host.id, id, explicit: false);
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          body(async, host, attempts, run);
          run.container.dispose();
          async.elapse(const Duration(minutes: 5));
        });
      }

      test('tries again at growing intervals, then gives up', () {
        retrying((async, host, attempts, run) {
          async.elapse(const Duration(seconds: 100));
          expect(attempts, [0, 3, 13, 43]);
          expect(run.sessions.clearedAttempts, contains(host.id));
          expect(
            _RestoreLab(
              async,
              db,
              hostRepo,
            ).wait(settings.getString(SettingKeys.openHostsRestore)),
            isNotNull,
          );
          async.elapse(const Duration(minutes: 10));
          expect(attempts, [0, 3, 13, 43, 103]);
          expect(
            _RestoreLab(
              async,
              db,
              hostRepo,
            ).wait(settings.getString(SettingKeys.openHostsRestore)),
            isNull,
          );
        });
      });

      test('pauses off screen and starts over on return', () {
        retrying((async, host, attempts, run) {
          async.elapse(const Duration(seconds: 20));
          expect(attempts, [0, 3, 13]);
          run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
          async.elapse(const Duration(seconds: 100));
          expect(attempts, [0, 3, 13]);
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          async.elapse(const Duration(seconds: 5));
          expect(attempts, [0, 3, 13, 120, 123]);
        });
      });

      for (final reachable in [true, false]) {
        test(
          'after a login by hand that ${reachable ? 'was refused, leaves it' : 'could not reach it, tries again'}',
          () {
            retrying((async, host, attempts, run) {
              async.elapse(const Duration(seconds: 1));
              expect(attempts, [0]);
              run.sessions
                ..simulateManualAttemptStarted(host.id)
                ..simulateManualAttemptSettled(
                  host.id,
                  refused: reachable,
                  unreachable: !reachable,
                );
              async.elapse(const Duration(seconds: 15));
              expect(attempts, reachable ? [0] : [0, 11]);
            });
          },
        );
      }

      test('does not repeat a failure that would happen again', () {
        retrying(
          (async, host, attempts, run) {
            async.elapse(const Duration(minutes: 5));
            expect(attempts, [0]);
          },
          result: const SshConnectionResult(
            success: false,
            error: 'Authentication failed: denied',
          ),
        );
      });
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

    test(
      'leaves hosts alone that the user closed while it still read them',
      () async {
        final hosts = [
          for (final name in ['cancelled', 'closed', 'dismissed', 'untouched'])
            await insertHost(label: name, hostname: '$name.local'),
        ];
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            for (final host in hosts)
              {'id': host.id, 'identity': openHostRestoreIdentity(host)},
          ],
        });
        final run = createHarness();
        addTearDown(run.container.dispose);
        run.sessions
          ..simulateManualAttemptStarted(hosts[0].id)
          ..simulateManualAttemptSettled(hosts[0].id, cancelled: true)
          ..simulateDisconnect(
            hosts[1].id,
            run.sessions.simulateConnect(
              hosts[1].id,
              hostIdentity: openHostRestoreIdentity(hosts[1]),
            ),
            explicit: true,
          )
          ..dismissLostConnectionsOfHost(hosts[2].id);
        await run.controller.flushForTesting();
        expect(run.sessions.connectCalls.map((call) => call.hostId), [
          hosts[3].id,
        ]);
      },
    );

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

    group('hosts that connect on launch', () {
      List<int> calls(_FakeActiveSessionsNotifier sessions) => [
        for (final call in sessions.connectCalls) call.hostId,
      ];

      test('connect though they were closed, without prompts', () async {
        await insertHost(label: 'A', hostname: 'a.local');
        final host = await insertHost(
          label: 'B',
          hostname: 'b.local',
          connectOnLaunch: true,
        );
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
        expect(
          run.sessions.connectCalls.single.allowInteractivePrompts,
          isFalse,
        );

        // Closing it is respected until the app opens again.
        run.sessions.simulateDisconnect(
          host.id,
          run.sessions.state.keys.single,
          explicit: true,
        );
        run.controller
          ..handleLifecycleStateChanged(AppLifecycleState.paused)
          ..handleLifecycleStateChanged(AppLifecycleState.resumed)
          ..settleAfterReturn();
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
      });

      test('connect when Reconnect open hosts is off', () async {
        final open = await insertHost(label: 'A', hostname: 'a.local');
        final host = await insertHost(
          label: 'B',
          hostname: 'b.local',
          connectOnLaunch: true,
        );
        await settings.setBool(
          SettingKeys.autoReconnectOpenHosts,
          value: false,
        );
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': open.id, 'identity': openHostRestoreIdentity(open)},
          ],
        });
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
        expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
      });

      test('connect once when they were also open', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'a.local',
          connectOnLaunch: true,
        );
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': host.id, 'identity': openHostRestoreIdentity(host)},
          ],
        });
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
      });

      test('connect at the new address when edited since', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'new.local',
          connectOnLaunch: true,
        );
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {'id': host.id, 'identity': 'a' * 64},
          ],
        });
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
        expect(
          run
              .sessions
              .connectCalls
              .single
              .cancellationToken!
              .expectedHostIdentity,
          openHostRestoreIdentity(host),
        );
      });

      test('wait until the app is unlocked', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'a.local',
          connectOnLaunch: true,
        );
        final run = createHarness(initialAuth: AuthState.locked);
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), isEmpty);
        run.auth.authState = AuthState.unlocked;
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
      });

      test(
        'connect again when a closed app opens in the same process',
        () async {
          final host = await insertHost(
            label: 'A',
            hostname: 'a.local',
            connectOnLaunch: true,
          );
          final run = createHarness();
          addTearDown(run.container.dispose);
          await run.controller.flushForTesting();
          run.sessions.simulateDisconnect(
            host.id,
            run.sessions.state.keys.single,
            explicit: true,
          );
          await run.controller.handleExplicitAppExit();
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          await run.controller.flushForTesting();
          expect(calls(run.sessions), [host.id, host.id]);

          // One that is still connected is left alone.
          await run.controller.handleExplicitAppExit();
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          await run.controller.flushForTesting();
          expect(calls(run.sessions), hasLength(2));
        },
      );

      test('stay closed when closed right after the app reopened', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'a.local',
          connectOnLaunch: true,
        );
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        await run.controller.handleExplicitAppExit();
        run.controller.handleLifecycleStateChanged(AppLifecycleState.resumed);
        // The connections are still being checked.
        run.sessions.simulateDisconnect(
          host.id,
          run.sessions.state.keys.single,
          explicit: true,
        );
        run.controller.settleAfterReturn();
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
      });

      test('connect after an attempt from before the reopening ends', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'a.local',
          connectOnLaunch: true,
        );
        final attempts = <Completer<SshConnectionResult>>[];
        final run = createHarness(
          onConnect: (_, _) {
            final attempt = Completer<SshConnectionResult>();
            attempts.add(attempt);
            return attempt.future;
          },
        );
        addTearDown(run.container.dispose);
        await pumpEventQueue();
        expect(attempts, hasLength(1));

        await run.controller.handleExplicitAppExit();
        run.controller
          ..handleLifecycleStateChanged(AppLifecycleState.resumed)
          ..settleAfterReturn();
        await pumpEventQueue();
        expect(attempts, hasLength(1));

        attempts.first.complete(
          const SshConnectionResult(success: false, cancelled: true),
        );
        await pumpEventQueue();
        expect(calls(run.sessions), [host.id, host.id]);
        attempts.last.complete(
          const SshConnectionResult(success: true, connectionId: 7),
        );
        await run.controller.flushForTesting();
        expect(calls(run.sessions), hasLength(2));
      });

      for (final reconnectOpenHosts in [true, false]) {
        test('stop when turned off before a retry, with Reconnect open hosts '
            '${reconnectOpenHosts ? 'on' : 'off'}', () async {
          final host = await insertHost(
            label: 'A',
            hostname: 'a.local',
            connectOnLaunch: true,
          );
          await settings.setBool(
            SettingKeys.autoReconnectOpenHosts,
            value: reconnectOpenHosts,
          );
          final attempt = Completer<SshConnectionResult>();
          final run = createHarness(onConnect: (_, _) => attempt.future);
          addTearDown(run.container.dispose);
          await pumpEventQueue();
          expect(calls(run.sessions), [host.id]);

          await (db.update(db.hosts)..where((row) => row.id.equals(host.id)))
              .write(const HostsCompanion(connectOnLaunch: Value(false)));
          attempt.complete(
            const SshConnectionResult(success: false, unreachable: true),
          );
          await run.controller.flushForTesting();
          // Coming back starts the next attempt without the delay.
          run.controller
            ..handleLifecycleStateChanged(AppLifecycleState.paused)
            ..handleLifecycleStateChanged(AppLifecycleState.resumed)
            ..settleAfterReturn();
          await run.controller.flushForTesting();
          expect(calls(run.sessions), [host.id]);
        });
      }

      test(
        'connect after an unlock when the app locked during startup',
        () async {
          final open = await insertHost(label: 'A', hostname: 'a.local');
          final host = await insertHost(
            label: 'B',
            hostname: 'b.local',
            connectOnLaunch: true,
          );
          await settings.setJson(SettingKeys.openHostsRestore, {
            'v': 1,
            'hosts': [
              {'id': open.id, 'identity': openHostRestoreIdentity(open)},
            ],
          });
          final repo = _GatedHostRepository(db);
          hostRepo = repo;
          final run = createHarness(initialAuth: AuthState.unlocked);
          addTearDown(run.container.dispose);
          await repo.reading.future;
          run.auth.authState = AuthState.locked;
          repo.gate.complete();
          await run.controller.flushForTesting();
          expect(calls(run.sessions), isEmpty);
          run.auth.authState = AuthState.unlocked;
          await run.controller.flushForTesting();
          expect(calls(run.sessions), unorderedEquals([open.id, host.id]));
        },
      );

      test('connect without a project when the open one is gone', () async {
        final host = await insertHost(
          label: 'A',
          hostname: 'a.local',
          connectOnLaunch: true,
        );
        await settings.setJson(SettingKeys.openHostsRestore, {
          'v': 1,
          'hosts': [
            {
              'id': host.id,
              'identity': openHostRestoreIdentity(host),
              'projects': ['b' * 64],
            },
          ],
        });
        final run = createHarness();
        addTearDown(run.container.dispose);
        await run.controller.flushForTesting();
        expect(calls(run.sessions), [host.id]);
        expect(
          run.sessions.connectCalls.single.cancellationToken!.restoreProjects,
          isEmpty,
        );
      });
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

    test('drops a background-dropped host when its reconnect fails', () async {
      final hostA = await insertHost(label: 'A', hostname: 'a.local');
      final release = Completer<SshConnectionResult>();
      final run = createHarness(onConnect: (_, _) => release.future);
      addTearDown(run.container.dispose);
      await run.controller.flushForTesting();

      final aId = run.sessions.simulateConnect(
        hostA.id,
        hostIdentity: openHostRestoreIdentity(hostA),
      );
      await run.controller.flushForTesting();

      run.controller.handleLifecycleStateChanged(AppLifecycleState.paused);
      run.sessions.simulateDisconnect(hostA.id, aId, explicit: false);
      run.controller
        ..handleLifecycleStateChanged(AppLifecycleState.resumed)
        ..settleAfterReturn();
      await pumpEventQueue();
      expect(run.sessions.connectCalls, hasLength(1));
      expect(await storedHostIds(), [hostA.id]);

      release.complete(
        const SshConnectionResult(success: false, error: 'Host not found'),
      );
      await run.controller.flushForTesting();
      expect(await settings.getString(SettingKeys.openHostsRestore), isNull);
    });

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

      test('gives every attempt its own full limit', () {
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
          expect(started(run.sessions), [for (final host in hosts) host.id]);
          // Only the silent ones are tried again.
          lab.async.elapse(const Duration(seconds: 5));
          expect(started(run.sessions).skip(hosts.length), [
            for (final host in hosts.take(6)) host.id,
          ]);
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

      test('gives up on a tunnel that does not open and tries again', () {
        restoring(
          (lab) => [
            lab.addHost(
              'behind',
              server: _silentServer,
              jumpHostId: lab.addHost('jump').id,
            ),
          ],
          (lab, hosts, run) {
            lab.async.elapse(const Duration(seconds: 31));
            expect(run.sessions.clearedAttempts, {hosts.single.id});

            lab._servers[hosts.single.hostname] = _reachableServer;
            lab.async.elapse(const Duration(seconds: 4));
            expect(lab.connected, contains(hosts.single.hostname));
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
