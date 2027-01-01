import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:clock/clock.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/nearby_sync_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/initial_sync.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/nearby_group.dart';
import 'package:monkeyssh/domain/services/nearby_network.dart';
import 'package:monkeyssh/domain/services/nearby_pro.dart';
import 'package:monkeyssh/domain/services/nearby_sync_controller.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/sync_snapshot.dart';

class _Broadcast extends Fake implements BonsoirBroadcast {
  final started = Completer<void>();
  final finish = Completer<void>();
  bool stopped = false;
  @override
  Future<void> initialize() async {}
  @override
  bool get isReady => !stopped;
  @override
  Stream<BonsoirBroadcastEvent>? get eventStream => const Stream.empty();
  @override
  Future<void> start() async {
    started.complete();
    await finish.future;
  }

  @override
  Future<void> stop() async {
    stopped = true;
  }
}

class _Discovery extends Fake implements BonsoirDiscovery {
  final events = StreamController<BonsoirDiscoveryEvent>.broadcast(sync: true);
  @override
  bool get isReady => !events.isClosed;
  @override
  Stream<BonsoirDiscoveryEvent>? get eventStream => events.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() => events.close();
}

class _PaidBilling extends Fake implements MonetizationService {
  _PaidBilling([MonetizationState? state])
    : currentState =
          state ??
          MonetizationState.initial(debugUnlockAvailable: false)
              .copyWith(entitlements: const MonetizationEntitlements.pro());

  @override
  final MonetizationState currentState;

  @override
  void setNearbyProUntil(DateTime? until) {}
}

class _Network extends Fake implements NearbyNetwork {
  final started = Completer<void>();
  bool closed = false;
  int checks = 0;
  Future<void> Function()? onCheck;
  late void Function() receipt;
  @override
  late Future<void> Function(SyncLibrary) accept;
  late void Function(Object) report;
  late Future<SyncLibrary> Function() capture;

  @override
  Future<void> start() async {
    started.complete();
    await startGate;
  }

  Future<void>? startGate;

  @override
  Future<void> sync() async {
    checks++;
    await onCheck?.call();
    receipt();
  }

  @override
  void close() => closed = true;
}

class _SelectRecorder extends QueryInterceptor {
  final selects = <(String, List<Object?>)>[];

  int count(bool Function(String sql, List<Object?> args) matches) =>
      selects.where((select) => matches(select.$1, select.$2)).length;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    selects.add((statement, args));
    return super.runSelect(executor, statement, args);
  }
}

class _Device {
  _Device(this.code);

  final String code;
  final queries = _SelectRecorder();
  late final db = AppDatabase.forTesting(
    NativeDatabase.memory().interceptWith(queries),
  );
  final encryption = SecretEncryptionService.forTesting();
  late final hosts = HostRepository(db, encryption);
  late final keys = KeyRepository(db, encryption);
  late final sync = NearbySyncRepository(db, hosts, keys, encryption);
  late String link;
  int reads = 0;

  Future<void> init() async {
    addTearDown(db.close);
    await sync.enroll(code);
    link = (await sync.enrollment.first)!;
  }

  Future<SyncLibrary> snapshot() {
    reads++;
    return sync.reconcile(enrollment: link, active: () => true);
  }

  Future<void> accept(SyncLibrary remote) async {
    await sync.reconcile(enrollment: link, active: () => true, remote: remote);
  }

  Future<int> add(String label) => hosts.insert(
    HostsCompanion.insert(
      label: label,
      hostname: 'example.test',
      username: 'user',
    ),
  );
}

Future<void> _exchange(
  _Device a,
  _Device b, {
  bool failCommit = false,
  void Function()? onPaused,
  void Function()? clientAuthenticated,
  Clock? clientClock,
  NearbyProExchange? clientPro,
  NearbyProExchange? serverPro,
  int schema = NearbyGroup.currentSchemaVersion,
  void Function(SyncLibrary)? preview,
}) async {
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accept = listener.first;
  final client = await Socket.connect(listener.address, listener.port);
  final server = await accept;
  final name = NearbyGroup(b.code).advertise();
  try {
    await Future.wait([
      withClock(
        clientClock ?? clock,
        () =>
            (preview == null
                    ? NearbyGroup(a.code, pro: clientPro)
                    : NearbyGroup.preview(a.code, pro: clientPro))
                .exchange(
                  client,
                  initiator: true,
                  onPaused: onPaused,
                  onAuthenticated: clientAuthenticated,
                  advertisement: name,
                  snapshot: a.snapshot,
                  accept: preview == null
                      ? a.accept
                      : (data) async => preview(data),
                  active: () => true,
                  proofTimeout: const Duration(seconds: 30),
                ),
      ),
      NearbyGroup(b.code, pro: serverPro).exchange(
        server,
        initiator: false,
        schemaVersion: schema,
        advertisement: name,
        snapshot: b.snapshot,
        accept: failCommit
            ? (_) async => throw StateError('Commit failed')
            : b.accept,
        active: () => true,
        proofTimeout: const Duration(seconds: 30),
      ),
    ]);
  } finally {
    await listener.close();
  }
}

void main() {
  setUpAll(() {
    // Each simulated installation owns a separate in-memory SQLite database.
    final original = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = original,
    );
  });
  late _Device a;
  late _Device b;
  late _Device c;
  setUp(() async {
    final group = NearbyGroup.generate();
    a = _Device(group);
    b = _Device(group);
    c = _Device(group);
    await Future.wait([a.init(), b.init(), c.init()]);
  });

  test(
    'requires group proof before loading secrets and filters other groups',
    () async {
      final wrong = _Device(NearbyGroup.generate());
      await wrong.init();
      final name = NearbyGroup(a.code).advertise();
      expect(NearbyGroup(b.code).matches(name), isTrue);
      expect(NearbyGroup(wrong.code).matches(name), isFalse);
      expect(NearbyGroup(a.code).advertise(), isNot(name));
      expect(() => NearbyGroup('password'), throwsFormatException);
      await expectLater(_exchange(a, wrong), throwsA(anything));
      expect([a.reads, wrong.reads], [0, 0]);
    },
  );

  test('Linux uses physical Ethernet and Wi-Fi in both naming schemes', () {
    for (final name in [
      'eth0',
      'enp3s0',
      'ens33',
      'enx123456789abc',
      'wlp2s0',
      'wlan0',
    ]) {
      expect(NearbyNetwork.linuxLanInterface(name, hasDevice: true), isTrue);
      expect(NearbyNetwork.linuxLanInterface(name, hasDevice: false), isFalse);
    }
    for (final name in [
      'lo',
      'wwan0',
      'wg0',
      'tun0',
      'veth123',
      'docker0',
      'br0',
    ]) {
      expect(NearbyNetwork.linuxLanInterface(name, hasDevice: true), isFalse);
    }
  });

  group('shared Pro', () {
    const phone = '12345678-0000-4000-8000-000000000001';
    const tablet = '12345678-0000-4000-8000-000000000002';
    final start = DateTime.utc(2026);
    DateTime day(int days) => start.add(Duration(days: days));

    final free = MonetizationState.initial(
      debugUnlockAvailable: false,
    ).copyWith(billingAvailability: MonetizationBillingAvailability.available);
    MonetizationState paid(DateTime at) => free.copyWith(
      entitlements: const MonetizationEntitlements.pro(),
      activeProductId: MonetizationProductIds.androidPro,
      storeVerifiedAt: at,
    );

    test('relays across different clocks never extend the original month', () {
      final a = NearbyProSources()
        ..observe(start)
        ..publish(phone, paid(start));
      final b = NearbyProSources.fromWire(a.toWire(day(2)), day(5));
      final c = NearbyProSources.fromWire(b.toWire(day(13)), day(8));
      expect(c.sharedUntil()!.isAtSameMomentAs(day(28)), isTrue);
      b.merge(NearbyProSources.fromWire(c.toWire(day(10)), day(19)));
      expect(b.sharedUntil()!.isAtSameMomentAs(day(33)), isTrue);
      final stored = b.save('enrollment');
      final restored = NearbyProSources.restore(stored, 'enrollment')
        ..observe(day(33))
        ..merge(NearbyProSources.fromWire(a.toWire(day(3)), day(33)));
      expect(restored.sharedUntil(), isNull);
      expect(
        () => NearbyProSources.restore(stored, 'other'),
        throwsFormatException,
      );
      a
        ..observe(day(34))
        ..publish(phone, paid(day(34)));
      restored.merge(NearbyProSources.fromWire(a.toWire(day(34)), day(37)));
      expect(restored.sharedUntil(), isNotNull);
      restored
        ..observe(day(38))
        ..observe(day(36));
      expect(restored.sharedUntil(), isNull);
    });

    test(
      'withdrawal survives stale peers and leaves the second source intact',
      () {
        final first = NearbyProSources()
          ..observe(start)
          ..publish(phone, paid(start));
        final stale = NearbyProSources.fromWire(first.toWire(start), start);
        final second = NearbyProSources()
          ..observe(start)
          ..publish(tablet, paid(start));
        final relay = NearbyProSources()
          ..observe(start)
          ..merge(first)
          ..merge(second);
        first.publish(phone, free);
        relay
          ..merge(first)
          ..merge(stale);
        expect(relay.sharedUntil(), isNotNull);
        expect(relay.sharedUntil(writer: tablet), isNull);
        second.publish(tablet, paid(start), leaving: true);
        relay.merge(second);
        final downstream = NearbyProSources()
          ..observe(start)
          ..merge(relay)
          ..merge(stale);
        expect(downstream.sharedUntil(), isNull);
        first
          ..observe(day(1))
          ..publish(phone, paid(day(1)));
        downstream.merge(first);
        expect(downstream.sharedUntil(), isNotNull);
        final own = NearbyProSources()
          ..observe(start)
          ..merge(first, writer: phone);
        expect(own.sharedUntil(), isNull);
      },
    );

    test('debug, cached and relayed access cannot issue a fresh grant', () {
      final grants = NearbyProSources()
        ..observe(start)
        ..publish(phone, free.copyWith(nearbyPro: true))
        ..publish(
          phone,
          free.copyWith(
            debugUnlocked: true,
            entitlements: const MonetizationEntitlements.pro(),
          ),
        )
        ..publish(phone, paid(start).copyWith(storeVerifiedAt: null));
      expect(grants.toWire(start), isEmpty);
      for (final bad in [
        {
          phone: [1, -1],
        },
        {
          phone: [0, 100],
        },
        {
          phone: [1, 2592000001],
        },
        {
          'bad': [1, 1],
        },
        {phone: 'active'},
      ]) {
        expect(
          () => NearbyProSources.fromWire(bad, start),
          throwsFormatException,
        );
      }
    });

    test('only a verified lifetime transaction renews from presence alone', () {
      final state = paid(start).copyWith(
        activeProductId: MonetizationProductIds.iosProLifetimeProd,
        storeVerifiedLifetime: true,
      );
      final sources = NearbyProSources()
        ..observe(day(28))
        ..publish(phone, state);
      expect(sources.sharedUntil()!.isAtSameMomentAs(day(58)), isTrue);
    });

    test('proof processing delay cannot extend a relayed deadline', () async {
      var now = start;
      final source = NearbyProSources()
        ..observe(start)
        ..publish(phone, paid(start));
      final relay = NearbyProSources();
      await withClock(
        Clock.fixed(start),
        () => _exchange(
          a,
          b,
          clientClock: Clock(() => now),
          clientAuthenticated: () => now = day(1),
          clientPro: (
            read: () async => relay,
            receive: (peer) async => relay.merge(peer),
            allowed: () => true,
          ),
          serverPro: (
            read: () async => source,
            receive: (_) async {},
            allowed: () => true,
          ),
        ),
      );
      expect(
        relay.sharedUntil()?.millisecondsSinceEpoch,
        day(30).millisecondsSinceEpoch,
      );
    });

    test('real sockets carry a purchase through a relay, then stop both libraries on revocation', () async {
      final now = DateTime.now();
      final origin = NearbyProSources()
        ..observe(now)
        ..publish(phone, paid(now));
      final relay = NearbyProSources();
      final desktop = NearbyProSources();
      NearbyProExchange sharing(NearbyProSources sources) => (
        read: () async => sources,
        receive: (peer) async => sources.merge(peer),
        allowed: () => sources.sharedUntil() != null,
      );
      await a.add('phone');
      await _exchange(
        a,
        b,
        clientPro: sharing(origin),
        serverPro: sharing(relay),
      );
      await _exchange(
        b,
        c,
        clientPro: sharing(relay),
        serverPro: sharing(desktop),
      );
      expect(desktop.sharedUntil(), isNotNull);
      expect((await c.hosts.getAll()).single.label, 'phone');
      origin.publish(phone, free);
      await _exchange(
        a,
        b,
        clientPro: sharing(origin),
        serverPro: sharing(relay),
      );
      await _exchange(
        b,
        c,
        clientPro: sharing(relay),
        serverPro: sharing(desktop),
      );
      expect([a.reads, b.reads, c.reads], [1, 2, 1]);
      expect(desktop.sharedUntil(), isNull);
      final renewal = DateTime.now();
      origin
        ..observe(renewal)
        ..publish(phone, paid(renewal));
      await _exchange(
        b,
        a,
        clientPro: sharing(relay),
        serverPro: sharing(origin),
      );
      expect(relay.sharedUntil(), isNotNull);
      // An older client can still exchange when local access is active.
      await _exchange(b, c, clientPro: sharing(relay));
      expect(c.reads, 2);
    });

    test(
      'leaving broadcasts the source withdrawal before deleting membership',
      () async {
        final relay = NearbyProSources();
        final network = _Network();
        final controller = NearbySyncController(
          a.sync,
          billing: _PaidBilling(paid(DateTime.now())),
          networkFactory:
              ({
                required group,
                required snapshot,
                required accept,
                required onReceipt,
                required onError,
              }) => network
                ..receipt = onReceipt
                ..onCheck = () => _exchange(
                  a,
                  b,
                  clientPro: group.pro,
                  serverPro: (
                    read: () async => relay,
                    receive: (incoming) async => relay.merge(incoming),
                    allowed: () => relay.sharedUntil() != null,
                  ),
                ),
        );
        addTearDown(controller.dispose);
        controller.setAllowed(allowed: true);
        await network.started.future;
        await controller.syncNow();
        expect(relay.sharedUntil(), isNotNull);
        await controller.forget();
        expect(relay.sharedUntil(), isNull);
        expect(await a.sync.enrollment.first, isNull);
        expect(a.reads, 1);
      },
    );

    test('free Windows join rechecks the grant, persists only on commit, and forgets immediately', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await c.sync.forget();
      final settings = SettingsService(c.db);
      final billing = MonetizationService(settings);
      addTearDown(billing.dispose);
      await billing.initialize();
      expect(
        billing.currentState.billingAvailability,
        MonetizationBillingAvailability.unsupported,
      );
      final now = DateTime.now();
      final member = NearbyProSources()
        ..observe(now)
        ..publish(phone, paid(now));
      var joined = Completer<NearbyGroup>();
      final controller = NearbySyncController(
        c.sync,
        billing: billing,
        networkFactory:
            ({
              required group,
              required snapshot,
              required accept,
              required onReceipt,
              required onError,
            }) {
              final network = _Network()
                ..receipt = onReceipt
                ..capture = snapshot;
              if (group.previewOnly) {
                network.onCheck = () async {
                  await _exchange(
                    c,
                    b,
                    clientPro: group.pro,
                    onPaused: () => onError(const NoNearbyPro()),
                    serverPro: (
                      read: () async => member,
                      receive: (_) async => fail('preview cannot publish'),
                      allowed: () => true,
                    ),
                    preview: (library) => unawaited(accept(library)),
                  );
                };
              } else {
                joined.complete(group);
              }
              return network;
            },
      );
      addTearDown(controller.dispose);
      controller.setAllowed(allowed: true);
      await expectLater(controller.enroll(c.code), throwsStateError);
      final preview = await controller.previewJoin(c.code, current: () => true);
      expect(billing.currentState.isProUnlocked, isFalse);
      expect(await settings.getString(SettingKeys.nearbyProSources), isNull);
      member.publish(phone, free);
      // A revoked member rejects the second sample. Even an otherwise
      // unchanged preview cannot unlock or persist a group membership.
      await expectLater(
        controller.join(
          c.code,
          preview,
          InitialSyncMode.merge,
          current: () => true,
        ),
        throwsA(isA<NoNearbyPro>()),
      );
      expect(await c.sync.enrollment.first, isNull);
      final renewed = DateTime.now();
      member
        ..observe(renewed)
        ..publish(phone, paid(renewed));
      await controller.join(
        c.code,
        preview,
        InitialSyncMode.merge,
        current: () => true,
      );
      await joined.future;
      expect(billing.currentState.usesNearbyPro, isTrue);
      // Simulate starting a new foreground session with no in-memory lease
      // and no reachable peers. Only the committed map can restore access.
      controller.setAllowed(allowed: false);
      billing.setNearbyProUntil(null);
      joined = Completer<NearbyGroup>();
      controller.setAllowed(allowed: true);
      final group = await joined.future;
      expect(billing.currentState.usesNearbyPro, isTrue);
      expect(billing.currentState.storeVerifiedAt, isNull);
      expect(
        await settings.getBool(SettingKeys.monetizationProUnlocked),
        isFalse,
      );
      expect(
        await settings.getString(SettingKeys.nearbyProSources),
        startsWith('ENCv1:'),
      );
      for (final feature in MonetizationFeature.values) {
        expect(await billing.canUseFeature(feature), isTrue);
      }
      member.publish(phone, free);
      await group.pro!.receive(member);
      expect(billing.currentState.isProUnlocked, isFalse);
      await expectLater(controller.pairingCode(), throwsStateError);
      final next = DateTime.now();
      member
        ..observe(next)
        ..publish(phone, paid(next));
      await group.pro!.receive(member);
      expect(billing.currentState.usesNearbyPro, isTrue);
      await controller.forget();
      expect(billing.currentState.isProUnlocked, isFalse);
      expect(await settings.getString(SettingKeys.nearbyProSources), isNull);
      await expectLater(group.pro!.receive(member), throwsStateError);
    });
  });

  test('a failed commit cannot be mistaken for a confirmed sync', () async {
    await a.add('shared');
    await expectLater(_exchange(a, b, failCommit: true), throwsA(anything));
    expect(await b.hosts.getAll(), isEmpty);
    await _exchange(a, b);
    expect((await b.hosts.getAll()).single.label, 'shared');
  });

  test(
    'three devices relay edits, preserve IDs, and retain deletion history',
    () async {
      final aId = await a.add('phone');
      final bId = await b.add('tablet');
      await _exchange(a, b);
      expect((await a.hosts.getById(aId))!.label, 'phone');
      expect((await b.hosts.getById(bId))!.label, 'tablet');
      await _exchange(b, c);
      await a.hosts.updateFields(
        aId,
        const HostsCompanion(notes: Value('one')),
      );
      await b.hosts.updateFields(
        bId,
        const HostsCompanion(notes: Value('two')),
      );
      await _exchange(a, b);
      await _exchange(b, c);
      expect(
        (await c.hosts.getAll()).map((h) => h.notes),
        unorderedEquals(['one', 'two']),
      );
      await a.hosts.delete(aId);
      await _exchange(a, b);
      await _exchange(c, b);
      await _exchange(c, a);
      for (final device in [a, b, c]) {
        expect((await device.hosts.getAll()).single.label, 'tablet');
      }
    },
  );

  test(
    'remaps references, encrypts on receipt, and leaves trust and usage local',
    () async {
      await b.add('different local id');
      final group = await a.db
          .into(a.db.groups)
          .insert(GroupsCompanion.insert(name: 'Work'));
      final key = await a.keys.insert(
        SshKeysCompanion.insert(
          name: 'demo',
          keyType: 'rsa',
          publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
          privateKey: 'private value',
          passphrase: const Value('key phrase'),
        ),
      );
      final jump = await a.add('bastion');
      final folder = await a.db
          .into(a.db.snippetFolders)
          .insert(SnippetFoldersCompanion.insert(name: 'shell'));
      final snippet = await a.db
          .into(a.db.snippets)
          .insert(
            SnippetsCompanion.insert(
              name: 'show',
              command: 'ls',
              folderId: Value(folder),
              autoExecute: const Value(true),
              usageCount: const Value(42),
            ),
          );
      final host = await a.hosts.insert(
        HostsCompanion.insert(
          label: 'remote',
          hostname: 'remote.test',
          username: 'user',
          keyId: Value(key),
          password: const Value('saved value'),
          groupId: Value(group),
          jumpHostId: Value(jump),
          autoConnectSnippetId: Value(snippet),
          agentHandoff: const Value(true),
          agentOrchestrator: const Value(true),
          autoForwardPorts: const Value(true),
          connectOnLaunch: const Value(true),
        ),
      );
      await a.db
          .into(a.db.portForwards)
          .insert(
            PortForwardsCompanion.insert(
              name: 'web',
              hostId: host,
              forwardType: 'local',
              localPort: 8000,
              remoteHost: 'localhost',
              remotePort: 80,
              autoStart: const Value(true),
            ),
          );
      await SettingsService(a.db)
          .setString(SettingKeys.hostAgentForwarding, 'local-only');
      await a.db
          .into(a.db.knownHosts)
          .insert(
            KnownHostsCompanion.insert(
              hostname: 'trusted.test',
              port: 22,
              keyType: 'rsa',
              fingerprint: 'local-only',
              hostKey: 'local-only',
            ),
          );
      await _exchange(a, b);
      final imported = (await b.hosts.getAll()).singleWhere(
        (h) => h.label == 'remote',
      );
      expect(imported.autoConnectRequiresConfirmation, isTrue);
      expect(
        imported.agentHandoff ||
            imported.agentOrchestrator ||
            imported.autoForwardPorts ||
            imported.connectOnLaunch,
        isFalse,
      );
      expect(imported.password, 'saved value');
      expect((await b.hosts.getById(imported.jumpHostId!))!.label, 'bastion');
      expect(
        (await b.keys.getById(imported.keyId!))!.privateKey,
        'private value',
      );
      expect((await b.db.select(b.db.groups).getSingle()).id, imported.groupId);
      final command = await b.db.select(b.db.snippets).getSingle();
      expect(command.id, imported.autoConnectSnippetId);
      expect(command.autoExecute, isFalse);
      expect(command.usageCount, 0);
      expect(
        command.folderId,
        (await b.db.select(b.db.snippetFolders).getSingle()).id,
      );
      final rule = await b.db.select(b.db.portForwards).getSingle();
      expect(rule.hostId, imported.id);
      expect(rule.autoStart, isFalse);
      expect(
        (await b.db.select(b.db.sshKeys).getSingle()).privateKey,
        startsWith('ENCv1:'),
      );
      expect(
        (await b.db.select(b.db.hosts).get())
            .singleWhere((h) => h.id == imported.id)
            .password,
        startsWith('ENCv1:'),
      );
      expect(await b.db.select(b.db.knownHosts).get(), isEmpty);
      expect(jsonEncode(await b.snapshot()), isNot(contains('local-only')));
      final before = jsonEncode(await b.snapshot());
      await b.hosts.updateLastConnected(imported.id);
      await _exchange(a, b);
      expect(jsonEncode(await b.snapshot()), before);
    },
  );

  test('abort on unreadable secrets, lock, or changed enrollment', () async {
    await a.add('safe');
    final remote = await a.snapshot();
    var unlocked = true;
    await expectLater(
      b.sync.reconcile(
        enrollment: b.link,
        active: () {
          final value = unlocked;
          unlocked = false;
          return value;
        },
        remote: remote,
      ),
      throwsStateError,
    );
    expect(await b.hosts.getAll(), isEmpty);
    await b.sync.forget();
    await expectLater(b.accept(remote), throwsStateError);
    await a.db
        .update(a.db.hosts)
        .write(const HostsCompanion(password: Value('ENCv1:unreadable')));
    await expectLater(a.snapshot(), throwsA(isA<UnreadableSyncSecrets>()));
  });

  test(
    'manual sync waits for a receipt, lock invalidates active callbacks',
    () async {
      final network = _Network();
      final controller = NearbySyncController(
        a.sync,
        billing: _PaidBilling(),
        networkFactory:
            ({
              required group,
              required snapshot,
              required accept,
              required onReceipt,
              required onError,
            }) {
              network
                ..receipt = onReceipt
                ..capture = snapshot;
              return network;
            },
      );
      addTearDown(controller.dispose);
      controller.setAllowed(allowed: true);
      await network.started.future;
      expect(controller.lastReceipt, isNull);
      await controller.syncNow();
      expect(network.checks, 1);
      final confirmed = controller.lastReceipt;
      expect(confirmed, isNotNull);
      controller.setAllowed(allowed: false);
      expect(network.closed, isTrue);
      network.receipt();
      expect(controller.lastReceipt, same(confirmed));
      await expectLater(network.capture(), throwsStateError);
      await expectLater(controller.pairingCode(), throwsStateError);
    },
  );

  test(
    'concurrent edits require an exact decision and converge after it',
    () async {
      final id = await a.add('original');
      await _exchange(a, b);
      await a.hosts.updateFields(
        id,
        const HostsCompanion(label: Value('left')),
      );
      await b.hosts.updateFields(
        (await b.hosts.getAll()).single.id,
        const HostsCompanion(label: Value('right')),
      );
      final remote = await b.snapshot();
      late final SyncConflict issue;
      try {
        await a.accept(remote);
        fail('Missing conflict');
      } on SyncConflict catch (error) {
        issue = error;
      }
      expect((await a.hosts.getById(id))!.label, 'left');
      await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        remote: remote,
        decisions: {issue.id: issue.choices.keys.last},
      );
      await _exchange(a, b);
      expect((await a.hosts.getById(id))!.label, 'right');
      expect((await b.hosts.getAll()).single.label, 'right');
    },
  );

  test('a label, password and cleared notes travel independently across three devices', () async {
    final id = await a.add('before');
    await a.hosts.updateFields(id, const HostsCompanion(notes: Value('old')));
    await _exchange(a, b);
    await _exchange(b, c);
    await a.hosts.updateFields(id, const HostsCompanion(label: Value('after')));
    await b.hosts.update(
      (await b.hosts.getAll()).single.copyWith(
        password: const Value('new value'),
      ),
    );
    await c.hosts.updateFields(
      (await c.hosts.getAll()).single.id,
      const HostsCompanion(notes: Value(null)),
    );
    final stale = await b.snapshot();
    await _exchange(a, b);
    await _exchange(b, c);
    await _exchange(c, a);
    await a.accept(stale);
    for (final device in [a, b, c]) {
      final host = (await device.hosts.getAll()).single;
      expect(host.label, 'after');
      expect(host.password, 'new value');
      expect(host.notes, isNull);
    }
    final before = await a.snapshot();
    await _exchange(c, a);
    expect(jsonEncode(await a.snapshot()), jsonEncode(before));
  });

  test('same-field choices preserve unrelated changes on both sides', () async {
    final id = await a.add('before');
    await _exchange(a, b);
    await a.hosts.updateFields(
      id,
      const HostsCompanion(
        label: Value('left'),
        notes: Value('from A'),
        color: Value('red'),
      ),
    );
    await b.hosts.updateFields(
      (await b.hosts.getAll()).single.id,
      const HostsCompanion(
        label: Value('right'),
        isFavorite: Value(true),
        color: Value('blue'),
      ),
    );
    final remote = await b.snapshot();
    final decisions = <String, String>{};
    for (var i = 0; i < 2; i++) {
      try {
        await a.sync.reconcile(
          enrollment: a.link,
          active: () => true,
          remote: remote,
          decisions: decisions,
        );
        fail('Expected another conflict');
      } on SyncConflict catch (e) {
        expect(decisions, isNot(contains(e.id)));
        decisions[e.id] = e.explanation!.contains('label')
            ? e.choices.keys.last
            : e.choices.keys.first;
      }
    }
    await a.sync.reconcile(
      enrollment: a.link,
      active: () => true,
      remote: remote,
      decisions: decisions,
    );
    await _exchange(a, b);
    for (final device in [a, b]) {
      final host = (await device.hosts.getAll()).single;
      expect(host.label, 'right');
      expect(host.color, 'red');
      expect(host.notes, 'from A');
      expect(host.isFavorite, isTrue);
    }
  });

  test(
    'a changed destination never acquires a concurrently changed password',
    () async {
      final id = await a.add('same');
      await _exchange(a, b);
      await a.hosts.updateFields(
        id,
        const HostsCompanion(hostname: Value('other.test')),
      );
      await b.hosts.update(
        (await b.hosts.getAll()).single.copyWith(
          password: const Value('confidential'),
        ),
      );
      final remote = await b.snapshot();
      try {
        await a.accept(remote);
        fail('Expected a connection conflict');
      } on SyncConflict catch (e) {
        expect(e.explanation, contains('password'));
        expect(
          [e.explanation, ...e.choices.values].join(),
          isNot(contains('confidential')),
        );
        await a.sync.reconcile(
          enrollment: a.link,
          active: () => true,
          remote: remote,
          decisions: {e.id: e.choices.keys.first},
        );
      }
      await _exchange(a, b);
      expect((await b.hosts.getAll()).single.password, isNull);
    },
  );

  test('a new host referencing a deleted key requires a decision', () async {
    final id = await a.keys.insert(
      SshKeysCompanion.insert(
        name: 'Shared',
        keyType: 'rsa',
        publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
        privateKey: 'private',
      ),
    );
    await _exchange(a, b);
    await a.keys.delete(id);
    await b.hosts.insert(
      HostsCompanion.insert(
        label: 'added',
        hostname: 'test',
        username: 'user',
        keyId: Value((await b.keys.getAll()).single.id),
      ),
    );
    final remote = await b.snapshot();
    late final SyncConflict issue;
    try {
      await a.accept(remote);
      fail('Missing conflict');
    } on SyncConflict catch (error) {
      issue = error;
    }
    expect(await a.keys.getAll(), isEmpty);
    expect(await a.hosts.getAll(), isEmpty);
    await a.sync.reconcile(
      enrollment: a.link,
      active: () => true,
      remote: remote,
      decisions: {issue.id: issue.choices.keys.first},
    );
    await _exchange(a, b);
    expect(
      (await a.hosts.getAll()).single.keyId,
      (await a.keys.getAll()).single.id,
    );
  });

  test(
    'a remote address change cannot inherit local agent forwarding',
    () async {
      final id = await a.add('server');
      await _exchange(a, b);
      final local = (await b.hosts.getAll()).single;
      await SettingsService(b.db).setJson(SettingKeys.hostAgentForwarding, {
        local.id.toString(): {'enabled': true},
      });
      await a.hosts.updateFields(
        id,
        const HostsCompanion(hostname: Value('changed.test')),
      );
      await expectLater(
        b.accept(await a.snapshot()),
        throwsA(isA<SyncForwardingEnabled>()),
      );
      expect((await b.hosts.getAll()).single.hostname, local.hostname);
    },
  );

  test(
    'missing local references need an explicit decision before detaching',
    () async {
      final id = await a.keys.insert(
        SshKeysCompanion.insert(
          name: 'Old',
          keyType: 'rsa',
          publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
          privateKey: 'private',
        ),
      );
      final host = await a.hosts.insert(
        HostsCompanion.insert(
          label: 'Linked',
          hostname: 'host.test',
          username: 'user',
          keyId: Value(id),
        ),
      );
      await _exchange(a, b);
      // Versions that did not detach hosts left the deleted key's id behind.
      await a.db.customStatement('PRAGMA foreign_keys = OFF');
      await a.db.delete(a.db.sshKeys).go();
      late final SyncConflict issue;
      try {
        await a.snapshot();
        fail('Missing local decision');
      } on SyncConflict catch (error) {
        issue = error;
      }
      expect((await a.hosts.getById(host))!.keyId, id);
      await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        decisions: {issue.id: issue.choices.keys.single},
      );
      await _exchange(a, b);
      expect((await b.hosts.getAll()).single.keyId, isNull);
      expect(await b.keys.getAll(), isEmpty);
    },
  );

  test('deleting a key detaches its hosts on every device', () async {
    final id = await a.keys.insert(
      SshKeysCompanion.insert(
        name: 'Old',
        keyType: 'rsa',
        publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
        privateKey: 'private',
      ),
    );
    await a.hosts.insert(
      HostsCompanion.insert(
        label: 'Linked',
        hostname: 'host.test',
        username: 'user',
        keyId: Value(id),
      ),
    );
    await _exchange(a, b);
    expect((await b.hosts.getAll()).single.keyId, isNotNull);

    await a.keys.delete(id);
    await _exchange(a, b);
    expect((await b.hosts.getAll()).single.keyId, isNull);
    expect(await b.keys.getAll(), isEmpty);
  });

  test(
    'applying many changed hosts and rules reads local grants once',
    () async {
      const hostCount = 12;
      for (var i = 0; i < hostCount; i++) {
        final host = await a.add('host $i');
        await a.db
            .into(a.db.portForwards)
            .insert(
              PortForwardsCompanion.insert(
                name: 'rule $i',
                hostId: host,
                forwardType: 'local',
                localPort: 5000 + i,
                remoteHost: 'localhost',
                remotePort: 80,
              ),
            );
      }
      await _exchange(a, b);

      // Local grants that a rename keeps and a new address does not.
      final settings = SettingsService(b.db);
      final byLabel = {
        for (final host in await b.hosts.getAll()) host.label: host.id,
      };
      await settings.setJson(SettingKeys.agentLaunchPresets, {
        '${byLabel['host 0']}': {'tool': 'copilotCli'},
        '${byLabel['host 1']}': {'tool': 'copilotCli'},
      });
      await b.hosts.updateFields(
        byLabel['host 2']!,
        const HostsCompanion(autoConnectRequiresConfirmation: Value(true)),
      );
      await b.db
          .update(b.db.portForwards)
          .write(const PortForwardsCompanion(autoStart: Value(true)));

      for (final host in await a.hosts.getAll()) {
        await a.hosts.updateFields(
          host.id,
          HostsCompanion(
            notes: const Value('edited'),
            hostname: host.label == 'host 0' || host.label == 'host 3'
                ? const Value('moved.test')
                : const Value.absent(),
          ),
        );
      }
      await a.db
          .update(a.db.portForwards)
          .write(const PortForwardsCompanion(localHost: Value('127.0.0.1')));
      for (final forward in await a.db.select(a.db.portForwards).get()) {
        await (a.db.update(
          a.db.portForwards,
        )..where((row) => row.id.equals(forward.id))).write(
          PortForwardsCompanion(name: Value('${forward.name} edited')),
        );
      }
      final remote = await a.snapshot();
      b.queries.selects.clear();
      await b.accept(remote);

      for (final key in [
        SettingKeys.agentLaunchPresets,
        SettingKeys.hostAgentForwarding,
      ]) {
        expect(
          b.queries.count((_, args) => args.contains(key)),
          1,
          reason: key,
        );
      }
      expect(
        b.queries.count(
          (sql, args) => sql.contains('"port_forwards"') && args.isNotEmpty,
        ),
        0,
      );
      // HostRepository.update reads the stored password once per saved host.
      expect(
        b.queries.count(
          (sql, args) => sql.contains('FROM "hosts"') && args.isNotEmpty,
        ),
        lessThanOrEqualTo(hostCount),
      );

      final hosts = {
        for (final host in await b.hosts.getAll()) host.label: host,
      };
      expect(hosts.values.map((host) => host.notes), everyElement('edited'));
      expect(
        {
          for (final host in hosts.values)
            if (host.autoConnectRequiresConfirmation) host.label,
        },
        {'host 0', 'host 2'},
      );
      final forwards = await b.db.select(b.db.portForwards).get();
      expect(forwards, hasLength(hostCount));
      expect(
        forwards.map((forward) => forward.name),
        everyElement(endsWith('edited')),
      );
      expect(
        {
          for (final forward in forwards)
            if (!forward.autoStart) forward.hostId,
        },
        {hosts['host 0']!.id, hosts['host 3']!.id},
      );
    },
  );

  test(
    'separate decisions handle two dependents and a cascading deletion',
    () async {
      final id = await a.keys.insert(
        SshKeysCompanion.insert(
          name: 'Shared',
          keyType: 'rsa',
          publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
          privateKey: 'private',
        ),
      );
      await _exchange(a, b);
      await a.keys.delete(id);
      final key = (await b.keys.getAll()).single.id;
      for (final name in ['one', 'two']) {
        final host = await b.hosts.insert(
          HostsCompanion.insert(
            label: name,
            hostname: 'host.test',
            username: 'user',
            keyId: Value(key),
          ),
        );
        if (name == 'one') {
          await b.db
              .into(b.db.portForwards)
              .insert(
                PortForwardsCompanion.insert(
                  name: 'web',
                  hostId: host,
                  forwardType: 'local',
                  localPort: 5000,
                  remoteHost: 'localhost',
                  remotePort: 80,
                ),
              );
        }
      }
      final remote = await b.snapshot();
      final choices = <String, String>{};
      for (var i = 0; i < 3; i++) {
        try {
          await a.sync.reconcile(
            enrollment: a.link,
            active: () => true,
            remote: remote,
            decisions: choices,
          );
          fail('Expected a choice for each dependent');
        } on SyncConflict catch (issue) {
          expect(choices.containsKey(issue.id), isFalse);
          choices[issue.id] = issue.choices.keys.last;
        }
      }
      await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        remote: remote,
        decisions: choices,
      );
      await _exchange(a, b);
      expect(await b.hosts.getAll(), isEmpty);
      expect(await b.keys.getAll(), isEmpty);
      expect(await b.db.select(b.db.portForwards).get(), isEmpty);
    },
  );

  test('merging snippet descriptions keeps local approvals until the command changes', () async {
    final snippetId = await a.db
        .into(a.db.snippets)
        .insert(
          SnippetsCompanion.insert(
            name: 'startup',
            command: 'original',
            autoExecute: const Value(true),
          ),
        );
    final host = await a.hosts.insert(
      HostsCompanion.insert(
        label: 'host',
        hostname: 'host.test',
        username: 'user',
        autoConnectSnippetId: Value(snippetId),
      ),
    );
    await _exchange(a, b);
    await b.db
        .update(b.db.snippets)
        .write(const SnippetsCompanion(description: Value('updated')));
    await b.hosts.updateFields(
      (await b.hosts.getAll()).single.id,
      const HostsCompanion(label: Value('renamed')),
    );
    await _exchange(a, b);
    expect((await a.db.select(a.db.snippets).getSingle()).autoExecute, isTrue);
    expect(
      (await a.hosts.getById(host))!.autoConnectRequiresConfirmation,
      isFalse,
    );
    await b.db
        .update(b.db.snippets)
        .write(const SnippetsCompanion(command: Value('changed')));
    await b.hosts.updateFields(
      (await b.hosts.getAll()).single.id,
      const HostsCompanion(label: Value('another name')),
    );
    await _exchange(a, b);
    expect((await a.db.select(a.db.snippets).getSingle()).autoExecute, isFalse);
    expect(
      (await a.hosts.getById(host))!.autoConnectRequiresConfirmation,
      isTrue,
    );
  });

  test(
    'concurrent jump-host edits can be resolved without losing either host',
    () async {
      final x = await a.add('first');
      final y = await a.add('second');
      await _exchange(a, b);
      await a.hosts.updateFields(x, HostsCompanion(jumpHostId: Value(y)));
      final peers = await b.hosts.getAll();
      final bx = peers.singleWhere((h) => h.label == 'first');
      final by = peers.singleWhere((h) => h.label == 'second');
      await b.hosts.updateFields(
        by.id,
        HostsCompanion(jumpHostId: Value(bx.id)),
      );
      final remote = await b.snapshot();
      late final SyncConflict conflict;
      try {
        await a.accept(remote);
        fail('Expected cycle conflict');
      } on SyncConflict catch (error) {
        conflict = error;
      }
      expect(conflict.choices, hasLength(2));
      await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        remote: remote,
        decisions: {conflict.id: conflict.choices.keys.first},
      );
      await _exchange(a, b);
      for (final device in [a, b]) {
        final all = await device.hosts.getAll();
        expect(all, hasLength(2));
        expect(all.where((h) => h.jumpHostId != null), hasLength(1));
      }
    },
  );

  test(
    'a third device cannot hide a pending conflict with a stale host',
    () async {
      final id = await a.add('before');
      await _exchange(a, b);
      await _exchange(b, c);
      final stale = await c.snapshot();
      await a.hosts.updateFields(
        id,
        const HostsCompanion(label: Value('first')),
      );
      final other = (await b.hosts.getAll()).single;
      await b.hosts.updateFields(
        other.id,
        const HostsCompanion(label: Value('second')),
      );
      final network = _Network();
      final controller = NearbySyncController(
        a.sync,
        billing: _PaidBilling(),
        networkFactory:
            ({
              required group,
              required snapshot,
              required accept,
              required onReceipt,
              required onError,
            }) {
              network
                ..accept = accept
                ..report = onError
                ..capture = snapshot
                ..receipt = onReceipt;
              return network;
            },
      );
      addTearDown(controller.dispose);
      controller.setAllowed(allowed: true);
      await network.started.future;
      await network.capture();
      final remote = await b.snapshot();
      try {
        await network.accept(remote);
        fail('Missing conflict');
      } on SyncConflict catch (error) {
        network.report(error);
      }
      final issue = controller.conflict!;
      await network.accept(stale);
      network.receipt();
      expect(controller.conflict, same(issue));
      final resolved = await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        remote: remote,
        decisions: {issue.id: issue.choices.keys.last},
      );
      await network.accept(resolved);
      expect(controller.conflict, isNull);
      network.report(const SyncSizeLimitExceeded());
      expect(controller.problem, contains('5 MiB'));
    },
  );

  test(
    'closing during Bonjour startup stops the eventual registration',
    () async {
      final broadcast = _Broadcast();
      final network = NearbyNetwork(
        group: NearbyGroup(a.code),
        snapshot: a.snapshot,
        accept: a.accept,
        onReceipt: () {},
        onError: (_) {},
        address: () async => InternetAddress.loopbackIPv4,
        discovery: _Discovery(),
        broadcast: (_) => broadcast,
      );
      final opening = network.start();
      await broadcast.started.future;
      network.close();
      broadcast.finish.complete();
      await opening;
      expect(broadcast.stopped, isTrue);
    },
  );

  for (final mode in ['monkey_mux', 'tmux', null]) {
    test(
      'host projects travel through the group in order, including edits and removal ($mode)',
      () async {
        final id = await a.add('work');
        const projects = [
          HostProject(name: 'app', directory: '~/App code'),
          HostProject(
            name: 'api',
            directory: '/src/api',
            themes: (light: 'iterm2-github-light', dark: 'iterm2-dracula'),
          ),
        ];
        await a.hosts.updateFields(
          id,
          HostsCompanion(
            tmuxSessionName: Value(mode == null ? null : 'primary'),
            tmuxWorkingDirectory: Value(mode == null ? null : '/main'),
            remoteMuxBackend: Value(mode),
            projectDirectories: Value(
              encodeHostProjects(
                projects,
                primary: mode == null
                    ? inheritHostThemes
                    : (light: null, dark: 'iterm2-nord'),
              ),
            ),
          ),
        );
        await _exchange(a, b);
        final imported = (await b.hosts.getAll()).single;
        expect(imported.projects, [
          if (mode != null)
            const HostProject(
              name: 'primary',
              directory: '/main',
              themes: (light: null, dark: 'iterm2-nord'),
            ),
          ...projects,
        ]);
        expect(imported.remoteMuxBackend, mode);
        await b.hosts.updateFields(
          imported.id,
          HostsCompanion(
            hostname: const Value('moved.test'),
            projectDirectories: Value(
              encodeHostProjects(projects.reversed.toList()),
            ),
          ),
        );
        await _exchange(b, c);
        await _exchange(a, c);
        final updated = (await a.hosts.getById(id))!;
        expect(updated.hostname, 'moved.test');
        expect(
          decodeHostProjects(updated.projectDirectories),
          projects.reversed,
        );
        await a.hosts.updateFields(
          id,
          const HostsCompanion(projectDirectories: Value(null)),
        );
        await _exchange(a, b);
        expect((await b.hosts.getAll()).single.projects, isEmpty);
      },
    );
  }

  test('project conflicts keep the matching backend, directory and primary session together', () async {
    final id = await a.add('work');
    await _exchange(a, b);
    await a.hosts.updateFields(
      id,
      const HostsCompanion(
        tmuxSessionName: Value('first'),
        remoteMuxBackend: Value('tmux'),
        projectDirectories: Value('[{"name":"ui","directory":"/app/ui"}]'),
      ),
    );
    await b.hosts.updateFields(
      (await b.hosts.getAll()).single.id,
      const HostsCompanion(
        label: Value('renamed'),
        projectDirectories: Value('[{"name":"web","directory":"/app/site"}]'),
      ),
    );
    final remote = await b.snapshot();
    try {
      await a.accept(remote);
      fail('Expected a startup conflict');
    } on SyncConflict catch (issue) {
      expect(issue.id, endsWith('/startup'));
      expect(issue.choices.values.first, contains('ui'));
      expect(issue.choices.values.last, contains('/app/site'));
      await a.sync.reconcile(
        enrollment: a.link,
        active: () => true,
        remote: remote,
        decisions: {issue.id: issue.choices.keys.first},
      );
    }
    await _exchange(a, b);
    final saved = (await b.hosts.getAll()).single;
    expect(saved.label, 'renamed');
    expect(saved.remoteMuxBackend, 'tmux');
    expect(
      saved.projects.last,
      const HostProject(name: 'ui', directory: '/app/ui'),
    );
  });

  test('schema mismatches fail before either library is read', () async {
    await expectLater(
      _exchange(a, b, schema: 1),
      throwsA(isA<SyncSchemaMismatch>()),
    );
    expect([a.reads, b.reads], [0, 0]);
  });

  test('rejects incompatible fields, invalid ports and foreign envelopes atomically', () async {
    await a.add('host');
    final record = (await a.snapshot()).entries.single;
    Future<void> import(Map<String, dynamic> changes) => b.accept({
      record.key: SyncRecord(record.value.version, {
        ...record.value.value!,
        ...changes,
      }),
    });
    await expectLater(
      import({'futureField': true}),
      throwsA(isA<SyncSchemaMismatch>()),
    );
    await expectLater(import({'port': 65536}), throwsFormatException);
    for (final data in ['bad', '[{"name":"missing path"}]', 123]) {
      await expectLater(
        import({'projectDirectories': data}),
        throwsFormatException,
      );
    }
    await expectLater(
      import({'password': await a.encryption.encryptRequired('secret')}),
      throwsFormatException,
    );
    await expectLater(import({'label': false}), throwsFormatException);
    expect(await b.hosts.getAll(), isEmpty);
  });

  test('peer field order alone cannot cause a new local revision', () async {
    await a.add('host');
    final record = (await a.snapshot()).entries.single;
    await b.accept({
      record.key: SyncRecord(
        record.value.version,
        Map.fromEntries(record.value.value!.entries.toList().reversed),
      ),
    });
    expect((await b.snapshot())[record.key]!.version, record.value.version);
  });

  test('replacement clears local enrollment and prior versions', () async {
    final archive = await SecureTransferService(
      a.db,
      a.keys,
      a.hosts,
    ).createMigrationData();
    await SecureTransferService(
      b.db,
      b.keys,
      b.hosts,
    ).importMigrationData(data: archive, mode: MigrationImportMode.replace);
    expect(await b.sync.enrollment.first, isNull);
    expect(
      await SettingsService(b.db).getString(SettingKeys.nearbySyncState),
      isNull,
    );
    await expectLater(b.snapshot(), throwsStateError);
  });

  test('pairing waits through an inactive biometric callback and sync awaits startup', () async {
    final network = _Network();
    final open = Completer<void>();
    final controller = NearbySyncController(
      a.sync,
      billing: _PaidBilling(),
      networkFactory:
          ({
            required group,
            required snapshot,
            required accept,
            required onReceipt,
            required onError,
          }) {
            network
              ..capture = snapshot
              ..accept = accept
              ..receipt = onReceipt
              ..report = onError
              ..startGate = open.future;
            return network;
          },
    );
    addTearDown(controller.dispose);
    final waiting = controller.waitForPairing();
    expect(controller.canPair, isFalse);
    controller.setAllowed(allowed: true);
    expect(await waiting, isTrue);
    await network.started.future;
    final checking = controller.syncNow();
    await Future<void>.delayed(Duration.zero);
    expect(network.checks, 0);
    open.complete();
    await checking;
    expect(network.checks, 1);
    final host = await a.hosts.insert(
      HostsCompanion.insert(
        label: 'orphan',
        hostname: 'example.test',
        username: 'user',
        keyId: const Value(9876),
      ),
    );
    try {
      await network.capture();
      fail('Expected a missing link');
    } on SyncConflict catch (issue) {
      network.report(issue);
    }
    await controller.choose(controller.conflict!.choices.keys.single);
    expect(controller.conflict, isNull);
    expect((await a.hosts.getById(host))!.keyId, isNull);
  });

  test(
    'a grant on a dependent host blocks a change two jump hosts away',
    () async {
      final entry = await a.add('entry');
      final middle = await a.add('middle');
      final finalId = await a.add('last');
      await a.hosts.updateFields(
        middle,
        HostsCompanion(jumpHostId: Value(entry)),
      );
      await a.hosts.updateFields(
        finalId,
        HostsCompanion(jumpHostId: Value(middle)),
      );
      await _exchange(a, b);
      final local = (await b.hosts.getAll()).singleWhere(
        (h) => h.label == 'last',
      );
      final settings = SettingsService(b.db);
      await settings.setJson(SettingKeys.hostAgentForwarding, {
        local.id.toString(): {'enabled': true},
      });
      await b.hosts.setAutoForwardPorts(local.id, enabled: true);
      await a.hosts.updateFields(
        entry,
        const HostsCompanion(hostname: Value('new.example.test')),
      );
      final remote = await a.snapshot();
      await expectLater(
        b.accept(remote),
        throwsA(isA<SyncForwardingEnabled>()),
      );
      expect(
        (await b.hosts.getAll())
            .singleWhere((h) => h.label == 'entry')
            .hostname,
        'example.test',
      );
      expect((await b.hosts.getById(local.id))!.autoForwardPorts, isTrue);
      await settings.delete(SettingKeys.hostAgentForwarding);
      await b.accept(remote);
      expect((await b.hosts.getById(local.id))!.autoForwardPorts, isFalse);
    },
  );

  test(
    'live tunnels stop after route changes and cascaded deletes commit',
    () async {
      final host = await a.add('server');
      final forward = await a.db
          .into(a.db.portForwards)
          .insert(
            PortForwardsCompanion.insert(
              name: 'web',
              hostId: host,
              forwardType: 'local',
              localPort: 8080,
              remoteHost: 'localhost',
              remotePort: 80,
            ),
          );
      await _exchange(a, b);
      final previous = await b.db.select(b.db.portForwards).getSingle();
      await b.db
          .update(b.db.portForwards)
          .write(const PortForwardsCompanion(autoStart: Value(true)));
      final stopped = <(int, int, bool)>[];
      final repo = NearbySyncRepository(
        b.db,
        b.hosts,
        b.keys,
        b.encryption,
        onStopForward: (old, {required deleted}) async {
          final current = await b.db
              .select(b.db.portForwards)
              .getSingleOrNull();
          expect(current?.autoStart ?? false, isFalse);
          expect(current?.remotePort, deleted ? null : 81);
          stopped.add((old.id, old.remotePort, deleted));
        },
      );
      Future<void> apply() async {
        await repo.reconcile(
          enrollment: b.link,
          active: () => true,
          remote: await a.snapshot(),
        );
      }

      await a.db
          .update(a.db.portForwards)
          .write(const PortForwardsCompanion(name: Value('renamed')));
      await apply();
      expect(stopped, isEmpty);
      await (a.db.update(a.db.portForwards)
            ..where((row) => row.id.equals(forward)))
          .write(const PortForwardsCompanion(remotePort: Value(81)));
      final remote = await a.snapshot();
      var reads = 0;
      await expectLater(
        repo.reconcile(
          enrollment: b.link,
          active: () => ++reads == 1,
          remote: remote,
        ),
        throwsStateError,
      );
      expect(stopped, isEmpty);
      await apply();
      expect(stopped, [(previous.id, 80, false)]);
      await a.hosts.delete(host);
      await apply();
      expect(stopped, [(previous.id, 80, false), (previous.id, 81, true)]);
    },
  );

  test('Sync now retries a discovered peer after temporary TCP failure until service loss', () async {
    final broadcast = _Broadcast()..finish.complete();
    final discovery = _Discovery();
    final group = NearbyGroup(a.code);
    final service = BonsoirService(
      name: group.advertise(),
      type: '_monkeyssh._tcp',
      port: 6000,
      hostAddresses: const ['192.168.0.1'],
    );
    var attempts = 0;
    final network = NearbyNetwork(
      group: group,
      snapshot: a.snapshot,
      accept: a.accept,
      onReceipt: () {},
      onError: (_) {},
      address: () async => InternetAddress.loopbackIPv4,
      discovery: discovery,
      broadcast: (_) => broadcast,
      connect: (_, _) async {
        attempts++;
        throw const SocketException('offline');
      },
    );
    addTearDown(network.close);
    await network.start();
    discovery.events.add(
      BonsoirDiscoveryServiceResolvedEvent(service: service),
    );
    await Future<void>.delayed(Duration.zero);
    expect(attempts, 1);
    await network.sync();
    expect(attempts, 2);
    discovery.events.add(BonsoirDiscoveryServiceLostEvent(service: service));
    await network.sync();
    expect(attempts, 2);
  });

  test(
    'clearing tmux by sync requires a new review of the exposed command',
    () async {
      final id = await a.hosts.insert(
        HostsCompanion.insert(
          label: 'tmux',
          hostname: 'host.test',
          username: 'user',
          tmuxSessionName: const Value('work'),
          autoConnectCommand: const Value('hidden command'),
        ),
      );
      await _exchange(a, b);
      final local = (await b.hosts.getAll()).single;
      await b.hosts.updateFields(
        local.id,
        const HostsCompanion(autoConnectRequiresConfirmation: Value(false)),
      );
      await a.hosts.updateFields(
        id,
        const HostsCompanion(tmuxSessionName: Value(null)),
      );
      await _exchange(a, b);
      final exposed = (await b.hosts.getAll()).single;
      expect(exposed.tmuxSessionName, isNull);
      expect(exposed.autoConnectRequiresConfirmation, isTrue);
    },
  );

  test('a local launch preset still requires review when a peer clears the command and changes the endpoint', () async {
    final id = await a.hosts.insert(
      HostsCompanion.insert(
        label: 'server',
        hostname: 'before.test',
        username: 'user',
        autoConnectCommand: const Value('copilot'),
      ),
    );
    await _exchange(a, b);
    final host = (await b.hosts.getAll()).single;
    await SettingsService(b.db).setJson(SettingKeys.agentLaunchPresets, {
      host.id.toString(): {'tool': 'copilotCli'},
    });
    await b.hosts.updateFields(
      host.id,
      const HostsCompanion(autoConnectRequiresConfirmation: Value(false)),
    );
    await a.hosts.updateFields(
      id,
      const HostsCompanion(
        hostname: Value('after.test'),
        autoConnectCommand: Value(null),
      ),
    );
    await _exchange(a, b);
    final changed = (await b.hosts.getAll()).single;
    expect(changed.autoConnectCommand, isNull);
    expect(changed.autoConnectRequiresConfirmation, isTrue);
  });

  test('connect on launch survives a rename but not a changed route', () async {
    final entry = await a.add('entry');
    final bastion = await a.add('bastion');
    final server = await a.add('server');
    await a.hosts.updateFields(
      bastion,
      HostsCompanion(jumpHostId: Value(entry)),
    );
    await a.hosts.updateFields(
      server,
      HostsCompanion(jumpHostId: Value(bastion)),
    );
    await _exchange(a, b);
    final id = (await b.hosts.getAll())
        .singleWhere((host) => host.label == 'server')
        .id;
    Future<bool> afterSync(int changed, HostsCompanion change) async {
      await b.hosts.updateFields(
        id,
        const HostsCompanion(
          connectOnLaunch: Value(true),
          requirePostQuantum: Value(true),
        ),
      );
      await a.hosts.updateFields(changed, change);
      await _exchange(a, b);
      final edited = (await b.hosts.getById(id))!;
      expect(edited.requirePostQuantum, isTrue);
      return edited.connectOnLaunch;
    }

    expect(
      await afterSync(server, const HostsCompanion(label: Value('renamed'))),
      isTrue,
    );
    expect((await b.hosts.getById(id))!.label, 'renamed');
    expect(
      await afterSync(server, const HostsCompanion(hostname: Value('a.test'))),
      isFalse,
    );
    expect(
      await afterSync(bastion, const HostsCompanion(hostname: Value('b.test'))),
      isFalse,
    );
    expect(
      await afterSync(entry, const HostsCompanion(hostname: Value('c.test'))),
      isFalse,
    );
  });

  test('an active dependent session defers the entire route change until disconnect', () async {
    final jump = await a.add('bastion');
    final host = await a.add('server');
    await a.hosts.updateFields(host, HostsCompanion(jumpHostId: Value(jump)));
    await _exchange(a, b);
    final dependent = (await b.hosts.getAll()).singleWhere(
      (h) => h.label == 'server',
    );
    final busy = {dependent.id};
    final repo = NearbySyncRepository(
      b.db,
      b.hosts,
      b.keys,
      b.encryption,
      isRouteInUse: busy.contains,
    );
    await a.hosts.updateFields(
      jump,
      const HostsCompanion(hostname: Value('changed.test')),
    );
    final remote = await a.snapshot();
    Future<void> apply() async {
      await repo.reconcile(
        enrollment: b.link,
        active: () => true,
        remote: remote,
      );
    }

    await expectLater(apply(), throwsA(isA<SyncRouteInUse>()));
    expect(
      (await b.hosts.getById(dependent.jumpHostId!))!.hostname,
      'example.test',
    );
    busy.clear();
    await apply();
    expect(
      (await b.hosts.getById(dependent.jumpHostId!))!.hostname,
      'changed.test',
    );
  });

  test(
    'repairing a deleted jump respects dependent sessions through commit',
    () async {
      final jump = await a.add('jump');
      final middle = await a.add('middle');
      final server = await a.add('server');
      await a.hosts.updateFields(
        middle,
        HostsCompanion(jumpHostId: Value(jump)),
      );
      await a.hosts.updateFields(
        server,
        HostsCompanion(jumpHostId: Value(middle)),
      );
      await a.snapshot();
      await a.hosts.delete(jump);
      late final SyncConflict conflict;
      try {
        await a.snapshot();
        fail('missing link must be reviewed');
      } on SyncConflict catch (error) {
        conflict = error;
      }
      var checks = 0;
      final repository = NearbySyncRepository(
        a.db,
        a.hosts,
        a.keys,
        a.encryption,
        isRouteInUse: (id) => id == server && ++checks == 2,
      );
      Future<void> repair() async {
        await repository.reconcile(
          enrollment: a.link,
          active: () => true,
          decisions: {conflict.id: conflict.choices.keys.single},
        );
      }

      await expectLater(repair(), throwsA(isA<SyncRouteInUse>()));
      expect((await a.hosts.getById(middle))!.jumpHostId, jump);
      await repair();
      expect((await a.hosts.getById(middle))!.jumpHostId, isNull);
    },
  );

  test('foreground Wi-Fi change retires the old listener and starts fresh discovery', () async {
    var address = InternetAddress.loopbackIPv4;
    final first = _Broadcast()..finish.complete();
    final replacement = _Network();
    var count = 0;
    final controller = NearbySyncController(
      a.sync,
      billing: _PaidBilling(),
      networkFactory:
          ({
            required group,
            required snapshot,
            required accept,
            required onReceipt,
            required onError,
          }) {
            if (++count > 1) {
              replacement.receipt = onReceipt;
              return replacement;
            }
            return NearbyNetwork(
              group: group,
              snapshot: snapshot,
              accept: accept,
              onReceipt: onReceipt,
              onError: onError,
              discovery: _Discovery(),
              broadcast: (_) => first,
              address: () async => address,
            );
          },
    );
    addTearDown(controller.dispose);
    controller.setAllowed(allowed: true);
    await first.started.future;
    address = InternetAddress('192.168.1.42');
    await controller.syncNow();
    await replacement.started.future;
    expect(first.stopped, isTrue);
    expect(controller.checking, isFalse);
    await controller.syncNow();
    expect(replacement.checks, 1);
    expect(controller.lastReceipt, isNotNull);
  });

  test('failed cleanup survives the committed deletion and retries only unfinished rules', () async {
    final host = await a.add('host');
    for (final port in [80, 81]) {
      await a.db
          .into(a.db.portForwards)
          .insert(
            PortForwardsCompanion.insert(
              name: 'web-$port',
              hostId: host,
              forwardType: 'local',
              localPort: 8000 + port,
              remoteHost: 'localhost',
              remotePort: port,
            ),
          );
    }
    await _exchange(a, b);
    final attempts = <int, int>{};
    final repo = NearbySyncRepository(
      b.db,
      b.hosts,
      b.keys,
      b.encryption,
      onStopForward: (rule, {required deleted}) async {
        final count = attempts.update(
          rule.remotePort,
          (n) => n + 1,
          ifAbsent: () => 1,
        );
        if (rule.remotePort == 80 && count < 3) {
          throw StateError('close failed');
        }
      },
    );
    await a.hosts.delete(host);
    final remote = await a.snapshot();
    Future<void> apply() async {
      await repo.reconcile(
        enrollment: b.link,
        active: () => true,
        remote: remote,
      );
    }

    await expectLater(apply(), throwsA(isA<SyncCleanupPending>()));
    expect(await b.db.select(b.db.portForwards).get(), isEmpty);
    expect(repo.hasPendingCleanup, isTrue);
    expect(attempts, {80: 1, 81: 1});
    await expectLater(apply(), throwsA(isA<SyncCleanupPending>()));
    await apply();
    await apply();
    expect(repo.hasPendingCleanup, isFalse);
    expect(attempts, {80: 3, 81: 1});
  });

  test('text code represents the same full group secret as the QR', () async {
    final key = List.generate(32, (i) => i);
    final payload = 'monkeyssh-nearby-v1:${base64Url.encode(key)}';
    const expected =
        'AAAQEAYE AUDAOCAJ BIFQYDIO B4IBCEQT CQKRMFYY DENBWHA5 DYPWGDON';
    expect(NearbyGroup(payload).manualCode, expected);
    expect(
      NearbyGroup.decodeManualCode(
        expected.toLowerCase().replaceAll(' ', '-\n'),
      ),
      payload,
    );
    for (final input in [
      '',
      expected.substring(0, 55),
      'A$expected',
      expected.replaceFirst('A', 'B'),
      expected.replaceFirst('A', '1'),
      expected.replaceFirst('A', '0'),
      expected.replaceFirst('A', '!'),
    ]) {
      expect(NearbyGroup.decodeManualCode(input), isNull);
    }
    final typed = NearbyGroup.decodeManualCode(NearbyGroup(a.code).manualCode)!;
    final mac = _Device(typed);
    await mac.init();
    await mac.add('desktop');
    await _exchange(mac, a);
    expect((await a.hosts.getAll()).single.label, 'desktop');
  });

  group('initial sync', () {
    Future<InitialSyncPreview> review(List<SyncLibrary> members) =>
        a.sync.previewJoin(code: a.code, members: members, active: () => true);
    Future<void> join(
      InitialSyncPreview preview,
      List<SyncLibrary> members,
      InitialSyncMode mode,
    ) async {
      await a.sync.join(
        code: a.code,
        preview: preview,
        members: members,
        mode: mode,
        active: () => true,
      );
      a.link = (await a.sync.enrollment.first)!;
    }

    Future<List<String>> names(_Device device) async =>
        (await device.hosts.getAll()).map((host) => host.label).toList()
          ..sort();

    setUp(() async {
      await a.sync.forget();
    });

    test('a network preview cannot publish the joining library or apply an empty snapshot', () async {
      await a.add('private');
      await b.add('group');
      late SyncLibrary snapshot;
      await _exchange(
        a,
        b,
        preview: (data) => snapshot = data,
        failCommit: true,
      );
      expect(a.reads, 0);
      expect(await names(a), ['private']);
      expect(await names(b), ['group']);
      final before = await a.db.select(a.db.settings).get();
      final preview = await review([snapshot]);
      expect(preview.localOnly, 1);
      expect(preview.groupOnly, 1);
      expect(await a.sync.enrollment.first, isNull);
      expect(await a.db.select(a.db.settings).get(), before);
    });

    for (final mode in InitialSyncMode.values) {
      test(
        '${mode.name} keeps exactly the reviewed records across three devices',
        () async {
          await a.add('here');
          await b.add('there');
          await c.add('elsewhere');
          await SettingsService(a.db).setString(SettingKeys.themeMode, 'dark');
          final members = [await b.snapshot(), await c.snapshot()];
          final preview = await review(members);
          expect(preview.respondingDevices, 2);
          expect(preview.groupOnly, 2);
          expect(preview.localOnly, 1);
          await join(preview, members.reversed.toList(), mode);
          final expected = switch (mode) {
            InitialSyncMode.merge => ['elsewhere', 'here', 'there'],
            InitialSyncMode.thisDevice => ['here'],
            InitialSyncMode.group => ['elsewhere', 'there'],
          };
          expect(await names(a), expected);
          if (mode == InitialSyncMode.group) {
            // A discarded local record must not even appear as a tombstone.
            expect((await a.snapshot()).length, 2);
          }
          expect(
            await SettingsService(a.db).getString(SettingKeys.themeMode),
            'dark',
          );
          await _exchange(a, b);
          await _exchange(b, c);
          await _exchange(c, a);
          for (final device in [a, b, c]) {
            expect(await names(device), expected);
          }
          await expectLater(join(preview, members, mode), throwsStateError);
        },
      );
    }

    test(
      'a group import remaps jump hosts and protects the password on disk',
      () async {
        await a.add('local');
        final jump = await b.add('jump');
        await b.hosts.insert(
          HostsCompanion.insert(
            label: 'target',
            hostname: 'target.test',
            username: 'user',
            jumpHostId: Value(jump),
            projectDirectories: const Value(
              '[{"name":"web","directory":"~/web"}]',
            ),
            password: const Value('group value'),
          ),
        );
        final members = [await b.snapshot()];
        final preview = await review(members);
        await join(preview, members, InitialSyncMode.group);
        final rows = await a.hosts.getAll();
        final target = rows.singleWhere((host) => host.label == 'target');
        expect(
          target.jumpHostId,
          rows.singleWhere((host) => host.label == 'jump').id,
        );
        expect(target.password, 'group value');
        expect(
          target.projects.single,
          const HostProject(name: 'web', directory: '~/web'),
        );
        final raw = await a.db.select(a.db.hosts).get();
        expect(
          raw.singleWhere((h) => h.id == target.id).password,
          startsWith('ENCv1:'),
        );
        expect((await a.snapshot()).keys, unorderedEquals(members.single.keys));
      },
    );

    test('conflicting group edits must be resolved before joining', () async {
      final id = await b.add('original');
      await _exchange(b, c);
      await b.hosts.updateFields(
        id,
        const HostsCompanion(label: Value('option one')),
      );
      await c.hosts.updateFields(
        (await c.hosts.getAll()).single.id,
        const HostsCompanion(label: Value('option two')),
      );
      await expectLater(
        review([await b.snapshot(), await c.snapshot()]),
        throwsA(isA<SyncConflict>()),
      );
      expect(await a.sync.enrollment.first, isNull);
    });

    for (final mode in [InitialSyncMode.merge, InitialSyncMode.group]) {
      test(
        '${mode.name} uses host links to distinguish identical groups and preserve drafts',
        () async {
          final groupId = await b.db
              .into(b.db.groups)
              .insert(GroupsCompanion.insert(name: 'work'));
          final hostId = await b.add('target');
          await b.hosts.updateFields(
            hostId,
            HostsCompanion(groupId: Value(groupId)),
          );
          final group = (await b.db.select(b.db.groups).get()).single;
          final localGroup = await a.db
              .into(a.db.groups)
              .insert(
                group.toCompanion(false).copyWith(id: const Value.absent()),
              );
          final host = (await b.hosts.getAll()).single;
          final localHost = await a.hosts.insert(
            host
                .toCompanion(false)
                .copyWith(id: const Value.absent(), groupId: Value(localGroup)),
          );
          final draft =
              '${SettingKeys.acpComposerDraftHostPrefixes(localHost).first}"test"]';
          final settings = SettingsService(a.db);
          await settings.setString(draft, 'unsent');
          final remote = await b.snapshot();
          final linkedGroup = remote.keys.singleWhere(
            (id) => id.startsWith('group:'),
          );
          final members = [
            {...remote, 'group:zz-duplicate': remote[linkedGroup]!},
          ];
          final preview = await review(members);
          expect(preview.common, 2);
          expect(preview.localOnly, 0);
          expect(preview.groupOnly, 1);
          await join(preview, members, mode);
          final saved = (await a.hosts.getAll()).single;
          expect(saved.id, localHost);
          expect(saved.groupId, localGroup);
          expect(await settings.getString(draft), 'unsent');
          expect(await a.db.select(a.db.groups).get(), hasLength(2));
        },
      );
    }

    test('preview keeps completed replies across interrupted peers and reports incompatible schemas', () async {
      final discovery = _Discovery();
      final group = NearbyGroup.preview(a.code);
      final peers = <int, String>{
        for (final port in [6001, 6002, 6003, 6004]) port: group.advertise(),
      };
      final errors = <Object>[];
      final repairs = <Object>[];
      final replies = <SyncLibrary>[];
      final exchanges = <Future<void>>[];
      final network = NearbyNetwork(
        group: group,
        snapshot: a.snapshot,
        accept: (library) async => replies.add(library),
        onReceipt: () => fail('No receipt during preview'),
        onError: errors.add,
        address: () async => InternetAddress.loopbackIPv4,
        discovery: discovery,
        connect: (_, port) async {
          final listener = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final first = listener.first;
          final client = await Socket.connect(listener.address, listener.port);
          final peer = await first;
          await listener.close();
          var connected = true;
          final exchange = NearbyGroup(a.code).exchange(
            peer,
            initiator: false,
            advertisement: peers[port]!,
            snapshot: () async {
              if (port == 6002) connected = false;
              if (port == 6004) throw const UnreadableSyncSecrets();
              return b.snapshot();
            },
            accept: (_) async => fail('Preview wrote to a member'),
            active: () => connected,
            onPreviewFailure: repairs.add,
            schemaVersion: port == 6003 ? 1 : NearbyGroup.currentSchemaVersion,
          );
          exchanges.add(switch (port) {
            6002 => expectLater(exchange, throwsStateError),
            6003 => expectLater(exchange, throwsA(isA<SyncSchemaMismatch>())),
            _ => exchange,
          });
          return client;
        },
      );
      addTearDown(network.close);
      await network.start();
      for (final peer in peers.entries) {
        discovery.events.add(
          BonsoirDiscoveryServiceResolvedEvent(
            service: BonsoirService(
              name: peer.value,
              type: '_monkeyssh._tcp',
              port: peer.key,
              hostAddresses: const ['192.168.0.1'],
            ),
          ),
        );
      }
      await network.sync();
      await Future.wait(exchanges);
      expect(exchanges, hasLength(4));
      expect(replies, hasLength(1));
      expect(repairs.single, isA<UnreadableSyncSecrets>());
      expect(
        errors,
        unorderedEquals([
          isA<SyncSchemaMismatch>(),
          isA<MemberLibraryUnavailable>(),
        ]),
      );
    });

    test('group replacement reconsiders a duplicate shared by two hosts', () async {
      final group = await b.db
          .into(b.db.groups)
          .insert(GroupsCompanion.insert(name: 'same'));
      final originalGroup = (await b.db.select(b.db.groups).get()).single;
      await a.db.into(a.db.groups).insert(originalGroup.toCompanion(false));
      for (final name in ['one', 'two']) {
        final host = await b.add(name);
        await b.hosts.updateFields(host, HostsCompanion(groupId: Value(group)));
        await a.hosts.insert((await b.hosts.getById(host))!.toCompanion(false));
      }
      final local = await a.hosts.getAll();
      final draft =
          '${SettingKeys.acpComposerDraftHostPrefixes(local.last.id).first}"test"]';
      final settings = SettingsService(a.db);
      await settings.setString(draft, 'unsent');
      final remote = await b.snapshot();
      final first = remote.values.singleWhere(
        (record) => record.value?['label'] == 'one',
      );
      // The first candidate for "one" points at a folder with no "two".
      final members = [
        {
          ...remote,
          'group:!duplicate': remote[first.value!['groupId']]!,
          'host:!duplicate': SyncRecord(first.version, {
            ...first.value!,
            'groupId': 'group:!duplicate',
          }),
        },
      ];
      final preview = await review(members);
      expect(preview.common, 3);
      expect(preview.localOnly, 0);
      await join(preview, members, InitialSyncMode.group);
      for (final host in local) {
        expect((await a.hosts.getById(host.id))!.groupId, group);
      }
      expect(await settings.getString(draft), 'unsent');
    });

    test(
      'group replacement skips one binding to keep two hosts and their drafts',
      () async {
        final group = await b.db
            .into(b.db.groups)
            .insert(GroupsCompanion.insert(name: 'same'));
        final originalGroup = await b.db.select(b.db.groups).getSingle();
        await a.db.into(a.db.groups).insert(originalGroup.toCompanion(false));
        final drafts = <int, String>{};
        final settings = SettingsService(a.db);
        for (final name in ['one', 'two', 'three']) {
          final host = await b.add(name);
          await b.hosts.updateFields(
            host,
            HostsCompanion(groupId: Value(group)),
          );
          await a.hosts.insert(
            (await b.hosts.getById(host))!.toCompanion(false),
          );
          if (name == 'one') continue;
          final draft =
              '${SettingKeys.acpComposerDraftHostPrefixes(host).first}"test"]';
          drafts[host] = draft;
          await settings.setString(draft, 'unsent');
        }
        final remote = await b.snapshot();
        final first = remote.entries.singleWhere(
          (entry) => entry.value.value?['label'] == 'one',
        );
        final members = [
          {
            ...remote,
            'group:copy': remote[first.value.value!['groupId']]!,
            first.key: SyncRecord(first.value.version, {
              ...first.value.value!,
              'groupId': 'group:copy',
            }),
          },
        ];
        final preview = await review(members);
        expect(preview.common, 3);
        expect(preview.localOnly, 1);
        await join(preview, members, InitialSyncMode.group);
        for (final entry in drafts.entries) {
          expect((await a.hosts.getById(entry.key))!.groupId, group);
          expect(await settings.getString(entry.value), 'unsent');
        }
      },
    );

    test('independent split folders with a shared key do not multiply the search space', () async {
      final key = await b.keys.insert(
        SshKeysCompanion.insert(
          name: 'shared',
          keyType: 'rsa',
          publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwEkW+K+T0BVhCHT/6o4p9FdlaUJD/yPJfHziYQuwnK test',
          privateKey: 'private value',
        ),
      );
      await a.keys.insert((await b.keys.getAll()).single.toCompanion(false));
      for (var i = 0; i < 8; i++) {
        final group = await b.db
            .into(b.db.groups)
            .insert(GroupsCompanion.insert(name: 'group $i'));
        for (final label in ['A', 'B', 'C']) {
          final host = await b.add('$label$i');
          await b.hosts.updateFields(
            host,
            HostsCompanion(groupId: Value(group), keyId: Value(key)),
          );
          await a.hosts.insert(
            (await b.hosts.getById(host))!.toCompanion(false),
          );
        }
      }
      for (final group in await b.db.select(b.db.groups).get()) {
        await a.db.into(a.db.groups).insert(group.toCompanion(false));
      }
      final remote = await b.snapshot();
      for (final entry in remote.entries.toList()) {
        final row = entry.value.value!;
        if ((row['label'] as String?)?.startsWith('A') != true) continue;
        final copy = 'group:copy-${row['label']}';
        remote[copy] = remote[row['groupId']]!;
        remote[entry.key] = SyncRecord(entry.value.version, {
          ...row,
          'groupId': copy,
        });
      }
      final preview = await review([remote]);
      expect(preview.common, 25);
      expect(preview.localOnly, 8);
      await join(preview, [remote], InitialSyncMode.merge);
      final hosts = await a.hosts.getAll();
      expect(hosts, hasLength(32));
      expect(hosts.every((host) => host.keyId == key), isTrue);
      expect(await a.keys.getAll(), hasLength(1));
    });

    test('preview counts all peers and caps distinct record revisions', () {
      final replies = InitialSyncReplies();
      final large = 'x' * (SyncCipher.maxBytes ~/ 4);
      SyncLibrary revision(int n) => {
        'snippet:common': SyncRecord({'device': n}, {'command': large}),
      };
      for (var i = 0; i < 32; i++) {
        replies.add(revision(1));
      }
      expect(replies.members, hasLength(32));
      expect(replies.members.expand((member) => member.values), hasLength(1));
      for (var n = 2; n < 8; n++) {
        replies.add(revision(n));
      }
      expect(
        () => replies.add(revision(8)),
        throwsA(isA<PreviewSizeExceeded>()),
      );
    });

    test(
      'local snippet usage does not invalidate the reviewed library',
      () async {
        await a.db
            .into(a.db.snippets)
            .insert(SnippetsCompanion.insert(name: 'sample', command: 'ls'));
        final members = [await b.snapshot()];
        final preview = await review(members);
        await a.db
            .update(a.db.snippets)
            .write(
              SnippetsCompanion(
                lastUsedAt: Value(DateTime.now()),
                usageCount: const Value(3),
              ),
            );
        await join(preview, members, InitialSyncMode.merge);
        expect((await a.db.select(a.db.snippets).getSingle()).usageCount, 3);
      },
    );

    test(
      'an oversized member sends a size error to the preview reader',
      () async {
        await b.db
            .into(b.db.snippets)
            .insert(
              SnippetsCompanion.insert(
                name: 'sample',
                command: 'x' * SyncCipher.maxBytes,
              ),
            );
        await expectLater(
          _exchange(a, b, preview: (_) => fail('No partial library')),
          throwsA(isA<SyncSizeLimitExceeded>()),
        );
        expect(await a.sync.enrollment.first, isNull);
      },
    );

    test(
      'a merge keeps a restored record separate from a group deletion',
      () async {
        final id = await b.add('restored');
        final original = (await b.hosts.getAll()).single;
        final deletedId = (await b.snapshot()).keys.single;
        await b.hosts.delete(id);
        await a.hosts.insert(
          original.toCompanion(false).copyWith(id: const Value.absent()),
        );
        final members = [await b.snapshot()];
        final preview = await review(members);
        expect(preview.common, 0);
        expect(preview.localOnly, 1);
        expect(preview.groupOnly, 0);
        await join(preview, members, InitialSyncMode.merge);
        final first = await a.snapshot();
        expect(first[deletedId]!.value, isNull);
        expect(first, hasLength(2));
        await _exchange(a, b);
        expect(await names(b), ['restored']);
      },
    );

    test('preview discovery never listens or advertises, and samples a service once', () async {
      final discovery = _Discovery();
      final group = NearbyGroup.preview(a.code);
      final services = [
        for (var port = 6000; port <= 6004; port++)
          BonsoirService(
            name: NearbyGroup(a.code).advertise(),
            type: '_monkeyssh._tcp',
            port: port,
            hostAddresses: const ['192.168.0.1'],
          ),
      ];
      final lastStarted = Completer<void>();
      final attempts = <int>[];
      final network = NearbyNetwork(
        group: group,
        snapshot: a.snapshot,
        accept: a.accept,
        onReceipt: () => fail('No receipt during preview'),
        onError: (error) => fail('Unexpected error'),
        address: () async => InternetAddress.loopbackIPv4,
        discovery: discovery,
        broadcast: (_) => fail('Preview advertised'),
        connect: (_, port) async {
          attempts.add(port);
          // The first peer cannot finish until a worker reaches the fifth.
          if (port == 6000) await lastStarted.future;
          if (port == 6004) lastStarted.complete();
          throw const SocketException('offline');
        },
      );
      addTearDown(network.close);
      await network.start();
      for (var i = 0; i < 2; i++) {
        for (final service in services.take(4)) {
          discovery.events.add(
            BonsoirDiscoveryServiceResolvedEvent(service: service),
          );
        }
      }
      expect(attempts, isEmpty);
      final sampling = network.sync();
      // A late resolution must fill a free slot even after the initial
      // discovery interval has ended.
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      discovery.events.add(
        BonsoirDiscoveryServiceResolvedEvent(service: services.last),
      );
      await sampling.timeout(const Duration(seconds: 8));
      expect(
        attempts,
        unorderedEquals(services.map((service) => service.port)),
      );
    });

    test(
      'same content can match a renamed record and preserve local references',
      () async {
        final id = await b.add('initial');
        await b.snapshot();
        await b.hosts.updateFields(
          id,
          const HostsCompanion(label: Value('renamed')),
        );
        final original = (await b.hosts.getAll()).single;
        final localId = await a.hosts.insert(
          original.toCompanion(false).copyWith(id: const Value.absent()),
        );
        final members = [await b.snapshot()];
        final preview = await review(members);
        expect(preview.common, 1);
        expect(preview.localOnly, 0);
        expect(preview.groupOnly, 0);
        await join(preview, members, InitialSyncMode.merge);
        await _exchange(a, b);
        expect((await a.hosts.getAll()).single.id, localId);
        expect((await b.hosts.getAll()).single.label, 'renamed');
      },
    );

    test('cancels stale choices on a changed group, local edit, or lack of replies', () async {
      await a.add('keep');
      final id = await b.add('original');
      final original = [await b.snapshot()];
      final preview = await review(original);
      await expectLater(review([]), throwsA(isA<NoSyncMember>()));
      await expectLater(
        join(preview, [], InitialSyncMode.group),
        throwsA(isA<NoSyncMember>()),
      );
      await b.hosts.updateFields(id, const HostsCompanion(label: Value('new')));
      await expectLater(
        join(preview, [await b.snapshot()], InitialSyncMode.thisDevice),
        throwsA(isA<InitialSyncChanged>()),
      );
      await a.add('changed');
      await expectLater(
        join(preview, original, InitialSyncMode.group),
        throwsA(isA<InitialSyncChanged>()),
      );
      expect(await names(a), ['changed', 'keep']);
      expect(await a.sync.enrollment.first, isNull);
    });

    test('confirmed group replacement preserves concurrent changes from offline peers', () async {
      await b.add('prior');
      await _exchange(b, c);
      final member = [await b.snapshot()];
      await c.hosts.updateFields(
        (await c.hosts.getAll()).single.id,
        const HostsCompanion(label: Value('offline edit')),
      );
      await join(await review(member), member, InitialSyncMode.thisDevice);
      await _exchange(a, b);
      expect(await names(b), isEmpty);
      await expectLater(
        a.accept(await c.snapshot()),
        throwsA(isA<SyncConflict>()),
      );
      expect(await names(c), ['offline edit']);
    });

    test(
      'replacement of a busy route rolls back enrollment and all edits',
      () async {
        await a.add('active');
        await b.add('incoming');
        final members = [await b.snapshot()];
        final preview = await review(members);
        final locked = NearbySyncRepository(
          a.db,
          a.hosts,
          a.keys,
          a.encryption,
          isRouteInUse: (_) => true,
        );
        await expectLater(
          locked.join(
            code: a.code,
            members: members,
            preview: preview,
            mode: InitialSyncMode.group,
            active: () => true,
          ),
          throwsA(isA<SyncRouteInUse>()),
        );
        expect(await a.sync.enrollment.first, isNull);
        expect(await names(a), ['active']);
      },
    );
  });

  test('the migration path never carries pairing authority', () async {
    final transfer = SecureTransferService(a.db, a.keys, a.hosts);
    final local = SettingsService(a.db);
    await local.setBool(SettingKeys.monetizationProUnlocked, value: true);
    await local.setString(SettingKeys.nearbyProSources, 'local');
    final archive = await transfer.createMigrationData();
    final settings = archive['settings'] as Map;
    expect(settings.containsKey(SettingKeys.nearbyProSources), isFalse);
    expect(settings.containsKey(SettingKeys.monetizationProUnlocked), isFalse);
    expect(settings.containsKey(SettingKeys.nearbySyncKey), isFalse);
    expect(settings.containsKey(SettingKeys.nearbySyncState), isFalse);
    expect(a.link, startsWith('ENCv1:'));
    await b.sync.forget();
    await SecureTransferService(b.db, b.keys, b.hosts).importMigrationData(
      data: {
        ...archive,
        'settings': {
          SettingKeys.nearbySyncKey: a.link,
          SettingKeys.nearbySyncState: 'forged',
          SettingKeys.nearbyProSources: 'forged',
          SettingKeys.monetizationProUnlocked: 'true',
        },
      },
      mode: MigrationImportMode.merge,
    );
    expect(await b.sync.enrollment.first, isNull);
    expect(
      await SettingsService(b.db).getString(SettingKeys.nearbyProSources),
      isNull,
    );
    expect(
      await SettingsService(b.db).getBool(SettingKeys.monetizationProUnlocked),
      isFalse,
    );
    await transfer.importMigrationData(
      data: archive,
      mode: MigrationImportMode.replace,
    );
    expect(await local.getBool(SettingKeys.monetizationProUnlocked), isTrue);
    expect(await local.getString(SettingKeys.nearbyProSources), isNull);
  });
}
