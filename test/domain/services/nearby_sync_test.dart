import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/nearby_sync_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/nearby_group.dart';
import 'package:monkeyssh/domain/services/nearby_network.dart';
import 'package:monkeyssh/domain/services/nearby_sync_controller.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/sync_snapshot.dart';

class _Network extends Fake implements NearbyNetwork {
  final started = Completer<void>();
  bool closed = false;
  int checks = 0;
  late void Function() receipt;
  late Future<SyncLibrary> Function() capture;

  @override
  Future<void> start() async => started.complete();

  @override
  Future<void> sync() async {
    checks++;
    receipt();
  }

  @override
  void close() => closed = true;
}

class _Device {
  _Device(this.code);

  final String code;
  final db = AppDatabase.forTesting(NativeDatabase.memory());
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

Future<void> _exchange(_Device a, _Device b, {bool failCommit = false}) async {
  final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accept = listener.first;
  final client = await Socket.connect(listener.address, listener.port);
  final server = await accept;
  final name = NearbyGroup(b.code).advertise();
  try {
    await Future.wait([
      NearbyGroup(a.code).exchange(
        client,
        initiator: true,
        advertisement: name,
        snapshot: a.snapshot,
        accept: a.accept,
        active: () => true,
      ),
      NearbyGroup(b.code).exchange(
        server,
        initiator: false,
        advertisement: name,
        snapshot: b.snapshot,
        accept: failCommit
            ? (_) async => throw StateError('Commit failed')
            : b.accept,
        active: () => true,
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
          publicKey: 'public',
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
            imported.autoForwardPorts,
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

  test('a new host referencing a deleted key requires a decision', () async {
    final id = await a.keys.insert(
      SshKeysCompanion.insert(
        name: 'Shared',
        keyType: 'rsa',
        publicKey: 'public',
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

  test('the migration path never carries pairing authority', () async {
    final transfer = SecureTransferService(a.db, a.keys, a.hosts);
    final archive = await transfer.createMigrationData();
    final settings = archive['settings'] as Map;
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
        },
      },
      mode: MigrationImportMode.merge,
    );
    expect(await b.sync.enrollment.first, isNull);
  });
}
