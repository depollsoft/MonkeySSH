// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';

/// Inserts [count] SSH keys with encrypted private key + passphrase.
Future<void> _insertKeysWithSecrets(KeyRepository repo, int count) async {
  for (var i = 0; i < count; i++) {
    await repo.insert(
      SshKeysCompanion.insert(
        name: 'key-$i',
        keyType: 'ed25519',
        publicKey: 'ssh-ed25519 AAAA$i',
        privateKey: 'encrypted-key-payload-$i',
        passphrase: Value('passphrase-$i'),
      ),
    );
  }
}

class _PausedEncryptionService extends SecretEncryptionService {
  _PausedEncryptionService() : super.forTesting();

  Completer<void> started = Completer<void>();
  Completer<void> resume = Completer<void>();
  int validationCount = 0;
  int decryptCount = 0;

  @override
  bool isValidEncryptedEnvelope(String value) {
    validationCount++;
    return super.isValidEncryptedEnvelope(value);
  }

  bool pauseDecrypt = false;
  bool pauseEncrypt = false;
  bool failNextDecrypt = false;

  void resetPause() {
    started = Completer<void>();
    resume = Completer<void>();
  }

  @override
  Future<String?> decryptNullable(String? value) async {
    decryptCount++;
    final shouldFail = failNextDecrypt;
    if (shouldFail) {
      failNextDecrypt = false;
    }
    if (pauseDecrypt) {
      pauseDecrypt = false;
      final currentStarted = started;
      final currentResume = resume;
      if (!currentStarted.isCompleted) {
        currentStarted.complete();
      }
      await currentResume.future;
    }
    if (shouldFail) {
      throw StateError('transient decrypt failure');
    }
    return super.decryptNullable(value);
  }

  @override
  Future<String?> encryptNullable(String? value) async {
    if (pauseEncrypt) {
      pauseEncrypt = false;
      final currentStarted = started;
      final currentResume = resume;
      if (!currentStarted.isCompleted) {
        currentStarted.complete();
      }
      await currentResume.future;
    }
    return super.encryptNullable(value);
  }
}

/// Registers tests from decrypt_cost_characterization_test.dart.
void registerDataRepositoriesDecryptCostCharacterizationTests() {
  group('decrypt_cost_characterization', () {
    test('clear during a key list decrypt also rejects later rows', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = _PausedEncryptionService();
      final repository = KeyRepository(db, encryption);
      await _insertKeysWithSecrets(repository, 2);
      encryption.pauseDecrypt = true;
      final pending = repository.getAllDecryptable();
      await encryption.started.future;
      repository.clearDecryptionCache();
      encryption.resume.complete();
      expect((await pending).keys, hasLength(2));
      expect(repository.debugDecryptionCacheSize, 0);
    });

    for (final kind in ['host', 'key']) {
      test('$kind cache hits skip envelope validation until cleared', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryption = _PausedEncryptionService();
        final hosts = HostRepository(db, encryption);
        final keys = KeyRepository(db, encryption);
        await hosts.insert(
          HostsCompanion.insert(
            label: 'Host',
            hostname: 'example.com',
            username: 'user',
            password: const Value('secret'),
          ),
        );
        await _insertKeysWithSecrets(keys, 1);
        Future<void> read() async {
          if (kind == 'host') {
            expect((await hosts.getAll()).single.password, 'secret');
          } else {
            final key = (await keys.getAll()).single;
            expect(key.privateKey, 'encrypted-key-payload-0');
            expect(key.passphrase, 'passphrase-0');
          }
        }

        final secretCount = kind == 'host' ? 1 : 2;
        encryption.validationCount = 0;
        // Reads validate envelopes inside decryptNullable, without the separate
        // validation probe that previously classified corrupt data as plaintext.
        await read();
        expect(encryption.validationCount, 0);
        expect(encryption.decryptCount, secretCount);
        encryption.decryptCount = 0;
        await read();
        expect(encryption.validationCount, 0);
        expect(encryption.decryptCount, 0);
        hosts.clearDecryptionCache();
        keys.clearDecryptionCache();
        await read();
        expect(encryption.validationCount, 0);
        expect(encryption.decryptCount, secretCount);
        await read();
        expect(encryption.validationCount, 0);
        expect(encryption.decryptCount, secretCount);
      });

      for (final operation in [
        'decrypt',
        'migration',
        if (kind == 'host') 'update',
      ]) {
        test('$kind cache rejects $operation insertion after clear', () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final encryption = _PausedEncryptionService();
          final hosts = HostRepository(db, encryption);
          final keys = KeyRepository(db, encryption);
          final stored = operation == 'migration'
              ? 'secret'
              : (await encryption.encryptNullable('secret'))!;
          final id = kind == 'host'
              ? await db
                    .into(db.hosts)
                    .insert(
                      HostsCompanion.insert(
                        label: 'Host',
                        hostname: 'example.com',
                        username: 'user',
                        password: Value(stored),
                      ),
                    )
              : await db
                    .into(db.sshKeys)
                    .insert(
                      SshKeysCompanion.insert(
                        name: 'Key',
                        keyType: 'ed25519',
                        publicKey: 'public',
                        privateKey: stored,
                        passphrase: Value(stored),
                      ),
                    );
          final host = kind == 'host' && operation == 'update'
              ? await hosts.getById(id)
              : null;
          encryption
            ..pauseDecrypt = operation == 'decrypt'
            ..pauseEncrypt = operation != 'decrypt';
          final pending = operation == 'update'
              ? hosts.update(
                  host!.copyWith(password: const Value('new secret')),
                )
              : kind == 'host'
              ? hosts.getById(id)
              : keys.getById(id);
          await encryption.started.future;
          hosts.clearDecryptionCache();
          keys.clearDecryptionCache();
          encryption.resume.complete();
          await pending;
          expect(hosts.debugDecryptionCacheSize, 0);
          expect(keys.debugDecryptionCacheSize, 0);
          if (kind == 'host') {
            expect(
              (await hosts.getById(id))!.password,
              operation == 'update' ? 'new secret' : 'secret',
            );
            expect(hosts.debugDecryptionCacheSize, greaterThan(0));
          } else {
            expect(
              (await keys.getById(id))!.privateKey,
              operation == 'update' ? 'new secret' : 'secret',
            );
            expect(keys.debugDecryptionCacheSize, greaterThan(0));
          }
        });
      }
    }

    // ---------------------------------------------------------------------------
    // Cache correctness tests
    //
    // Verify that the ciphertext-diff cache does not corrupt decrypted values
    // across repeated calls, and that updated fields (new ciphertext) are still
    // correctly decrypted after the cache warms up.
    // ---------------------------------------------------------------------------
    group('Cache correctness – HostRepository', () {
      test(
        'repeated getAll calls return correct plaintext passwords',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          final enc = SecretEncryptionService.forTesting();
          final repo = HostRepository(db, enc);
          addTearDown(db.close);

          const password = 'cached-password';
          await repo.insert(
            HostsCompanion.insert(
              label: 'Host A',
              hostname: 'a.example.com',
              username: 'user',
              password: const Value(password),
            ),
          );

          // First call: cold cache – decrypt runs for real.
          final first = await repo.getAll();
          expect(first.first.password, password);

          // Second and third calls: cache hit – same result.
          final second = await repo.getAll();
          expect(second.first.password, password);
          final third = await repo.getAll();
          expect(third.first.password, password);
        },
      );

      test('cache does not serve stale value after password update', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = HostRepository(db, enc);
        addTearDown(db.close);

        final id = await repo.insert(
          HostsCompanion.insert(
            label: 'Host',
            hostname: 'h.example.com',
            username: 'user',
            password: const Value('old-password'),
          ),
        );

        // Warm the cache with the old password.
        expect((await repo.getById(id))!.password, 'old-password');
        expect(repo.debugDecryptionCacheSize, 1);

        // Update to a new password – this writes a new ciphertext (new nonce),
        // evicting the old ciphertext while remembering the new one.
        final host = await repo.getById(id);
        await repo.update(
          host!.copyWith(password: const Value('new-password')),
        );
        expect(repo.debugDecryptionCacheSize, 1);

        // Must return the new plaintext, not the stale cached one.
        final updated = await repo.getById(id);
        expect(updated!.password, 'new-password');

        // getAll must also reflect the new value.
        final all = await repo.getAll();
        expect(all.first.password, 'new-password');
      });

      test('cache evicts deleted host password plaintext', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = HostRepository(db, enc);
        addTearDown(db.close);

        final id = await repo.insert(
          HostsCompanion.insert(
            label: 'Host',
            hostname: 'h.example.com',
            username: 'user',
            password: const Value('deleted-password'),
          ),
        );

        expect((await repo.getById(id))!.password, 'deleted-password');
        expect(repo.debugDecryptionCacheSize, 1);

        await repo.delete(id);

        expect(repo.debugDecryptionCacheSize, 0);
      });

      test('hosts without passwords are unaffected by cache', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = HostRepository(db, enc);
        addTearDown(db.close);

        await repo.insert(
          HostsCompanion.insert(
            label: 'Key-auth host',
            hostname: 'k.example.com',
            username: 'user',
          ),
        );

        final hosts = await repo.getAll();
        expect(hosts.first.password, isNull);

        final again = await repo.getAll();
        expect(again.first.password, isNull);
      });
    });

    group('Cache correctness – KeyRepository', () {
      test('repeated getAll calls return correct decrypted private key and passphrase', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = KeyRepository(db, enc);
        addTearDown(db.close);

        const privateKey = 'encrypted-key-payload';
        const passphrase = 'key-passphrase';
        await repo.insert(
          SshKeysCompanion.insert(
            name: 'Test Key',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 AAAA',
            privateKey: privateKey,
            passphrase: const Value(passphrase),
          ),
        );

        for (var i = 0; i < 3; i++) {
          final keys = await repo.getAll();
          expect(keys.first.privateKey, privateKey);
          expect(keys.first.passphrase, passphrase);
        }
      });

      test(
        'cache does not serve stale private key after replacement',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          final enc = SecretEncryptionService.forTesting();
          final repo = KeyRepository(db, enc);
          addTearDown(db.close);

          final id = await repo.insert(
            SshKeysCompanion.insert(
              name: 'Key',
              keyType: 'ed25519',
              publicKey: 'ssh-ed25519 AAAA',
              privateKey: '-----BEGIN old',
            ),
          );

          // Warm up the cache.
          expect((await repo.getById(id))!.privateKey, '-----BEGIN old');
          expect(repo.debugDecryptionCacheSize, 1);

          final key = await repo.getById(id);
          await repo.delete(id);
          await repo.insert(
            key!
                .toCompanion(true)
                .copyWith(privateKey: const Value('-----BEGIN new')),
          );
          expect(repo.debugDecryptionCacheSize, 0);

          expect((await repo.getById(id))!.privateKey, '-----BEGIN new');

          final all = await repo.getAll();
          expect(all.first.privateKey, '-----BEGIN new');
        },
      );

      test('cache evicts deleted key plaintexts', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = KeyRepository(db, enc);
        addTearDown(db.close);

        final id = await repo.insert(
          SshKeysCompanion.insert(
            name: 'Key',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 AAAA',
            privateKey: '-----BEGIN deleted',
            passphrase: const Value('deleted-passphrase'),
          ),
        );

        final key = await repo.getById(id);
        expect(key!.privateKey, '-----BEGIN deleted');
        expect(key.passphrase, 'deleted-passphrase');
        expect(repo.debugDecryptionCacheSize, 2);

        await repo.delete(id);

        expect(repo.debugDecryptionCacheSize, 0);
      });

      test('keys without passphrase are unaffected by cache', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final enc = SecretEncryptionService.forTesting();
        final repo = KeyRepository(db, enc);
        addTearDown(db.close);

        await repo.insert(
          SshKeysCompanion.insert(
            name: 'No-passphrase key',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 AAAA',
            privateKey: 'encrypted-key-payload',
          ),
        );

        for (var i = 0; i < 2; i++) {
          final keys = await repo.getAll();
          expect(keys.first.passphrase, isNull);
        }
      });
    });

    group('In-flight coalescing & non-secret host queries', () {
      test(
        'concurrent reads of the same encrypted host coalesce into one decrypt',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final encryption = _PausedEncryptionService();
          final repo = HostRepository(db, encryption);
          final id = await repo.insert(
            HostsCompanion.insert(
              label: 'Host',
              hostname: 'example.com',
              username: 'user',
              password: const Value('top-secret'),
            ),
          );

          encryption
            ..decryptCount = 0
            ..pauseDecrypt = true;
          final read1 = repo.getById(id);
          await encryption.started.future;
          final read2 = repo.getById(id);
          final read3 = repo.getAll();
          await pumpEventQueue();
          encryption.resume.complete();

          final results = await Future.wait([read1, read2]);
          final all = await read3;
          expect(results[0]!.password, 'top-secret');
          expect(results[1]!.password, 'top-secret');
          expect(all.single.password, 'top-secret');
          expect(encryption.decryptCount, 1);
        },
      );

      test('failing in-flight decrypt cleans up so a subsequent read retries and succeeds', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryption = _PausedEncryptionService();
        final repo = HostRepository(db, encryption);
        final id = await repo.insert(
          HostsCompanion.insert(
            label: 'Host',
            hostname: 'example.com',
            username: 'user',
            password: const Value('top-secret'),
          ),
        );

        encryption
          ..decryptCount = 0
          ..pauseDecrypt = true
          ..failNextDecrypt = true;
        final read1 = repo.getById(id);
        await encryption.started.future;
        final read2 = repo.getById(id);
        final read1Expectation = expectLater(read1, throwsA(isA<StateError>()));
        final read2Expectation = expectLater(read2, throwsA(isA<StateError>()));
        await pumpEventQueue();
        encryption.resume.complete();
        await Future.wait([read1Expectation, read2Expectation]);

        expect(encryption.decryptCount, 1);
        expect(repo.debugDecryptionCacheSize, 0);

        // Next read retries cleanly instead of sticking on the failed future.
        final retried = await repo.getById(id);
        expect(retried!.password, 'top-secret');
        expect(encryption.decryptCount, 2);
        expect(repo.debugDecryptionCacheSize, 1);
      });

      test('clear during an in-flight decrypt does not populate cache or clobber a newer concurrent read', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryption = _PausedEncryptionService();
        final repo = HostRepository(db, encryption);
        final id = await repo.insert(
          HostsCompanion.insert(
            label: 'Host',
            hostname: 'example.com',
            username: 'user',
            password: const Value('top-secret'),
          ),
        );

        // Start first decrypt and pause it.
        encryption
          ..decryptCount = 0
          ..pauseDecrypt = true;
        final firstResume = encryption.resume;
        final staleRead = repo.getById(id);
        await encryption.started.future;

        // Clear cache while first decrypt is in flight, then start a second
        // generation of concurrent reads paused on a fresh completer.
        repo.clearDecryptionCache();
        encryption
          ..resetPause()
          ..pauseDecrypt = true;
        final secondResume = encryption.resume;
        final freshRead1 = repo.getById(id);
        await encryption.started.future;
        final freshRead2 = repo.getById(id);
        await pumpEventQueue();

        // Complete the stale decrypt first: it must not populate the cache
        // or remove the newer generation's in-flight entry.
        firstResume.complete();
        expect((await staleRead)!.password, 'top-secret');
        expect(repo.debugDecryptionCacheSize, 0);

        // Another read still coalesces onto the newer in-flight decrypt.
        final freshRead3 = repo.getById(id);
        await pumpEventQueue();
        secondResume.complete();
        final results = await Future.wait([freshRead1, freshRead2, freshRead3]);
        for (final host in results) {
          expect(host!.password, 'top-secret');
        }
        expect(encryption.decryptCount, 2);
        expect(repo.debugDecryptionCacheSize, 1);
      });

      test('non-secret host metadata, push, and notification prefs queries never decrypt passwords', () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryption = _PausedEncryptionService();
        final repo = HostRepository(db, encryption);
        final id = await repo.insert(
          HostsCompanion.insert(
            label: 'Prod',
            hostname: 'prod.example.com',
            username: 'ops',
            password: const Value('super-secret'),
            tmuxSessionName: const Value('work'),
            notifyAgentFinished: const Value(false),
          ),
        );

        encryption.decryptCount = 0;
        expect(await repo.getHostIds(), [id]);
        expect(await repo.getHostLabels(), {id: 'Prod'});
        final settings = await repo.getHostNotificationSettings();
        expect(settings[id]?.sessionName, 'work');
        expect(
          settings[id]?.endpoint ==
              (
                hostname: 'prod.example.com',
                port: 22,
                username: 'ops',
                jumpHostId: null,
              ),
          isTrue,
        );
        expect(settings[id]?.prefs.agentFinished, isFalse);
        expect((await repo.getNotificationPrefs(id))?.agentFinished, isFalse);
        final metadata = await repo.watchHostMetadata().first;
        expect(metadata.single.label, 'Prod');
        expect(metadata.single.password, isNull);
        await repo.watchHostChanges().first;

        final container = ProviderContainer(
          overrides: [hostRepositoryProvider.overrideWithValue(repo)],
        );
        addTearDown(container.dispose);

        final emitted = <HostNotificationPrefs>[];
        final sub = container.listen(hostNotificationPrefsProvider(id), (
          _,
          next,
        ) {
          if (next.asData case final data?) {
            emitted.add(data.value);
          }
        });
        final initialPrefs = await container.read(
          hostNotificationPrefsProvider(id).future,
        );
        expect(initialPrefs.agentFinished, isFalse);

        // Unrelated host write does not emit duplicate notification prefs.
        final countBefore = emitted.length;
        await repo.updateLastConnected(id);
        await pumpEventQueue();
        expect(emitted.length, countBefore);

        // Notification pref change emits the updated value.
        await repo.updateFields(
          id,
          const HostsCompanion(notifyAgentFinished: Value(true)),
        );
        await pumpEventQueue();
        expect(emitted.last.agentFinished, isTrue);

        sub.close();
        expect(encryption.decryptCount, 0);
      });
    });
  });
}
