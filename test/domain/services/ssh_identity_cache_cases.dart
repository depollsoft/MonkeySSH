// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/openssh_key_generator.dart';
import 'package:monkeyssh/domain/services/ssh_identity_cache.dart';

import '../../helpers/ssh_key_fixtures.dart';

/// Registers the [SshIdentityCache] tests.
void registerSshIdentityCacheTests() {
  group('SshIdentityCache', () {
    late List<(String, String?)> parsedKeys;
    late SshIdentityCache cache;

    setUp(() {
      parsedKeys = [];
      cache = SshIdentityCache(
        parse: (keys) {
          parsedKeys.addAll(keys);
          return parseOpenSshPrivateKeys(keys);
        },
      );
    });

    const protected = (sshEd25519EncryptedPrivateKey, sshKeyFixturePassphrase);
    const wrong = (sshEd25519EncryptedPrivateKey, 'incorrect');
    const plain = (sshEd25519PrivateKey, null);
    const unsupported = (
      '-----BEGIN DSA PRIVATE KEY-----\nAAAA\n-----END DSA PRIVATE KEY-----\n',
      null,
    );

    test('returns the same identities as parsing without a cache', () async {
      const keys = [
        wrong,
        ('invalid PEM', null),
        unsupported,
        protected,
        (sshRsaPrivateKey, ''),
        plain,
        protected,
      ];
      List<List<List<int>>> encoded(List<List<SSHKeyPair>> parsed) => [
        for (final pairs in parsed)
          [for (final pair in pairs) pair.toPublicKey().encode()],
      ];
      final expected = encoded(await parseOpenSshPrivateKeys(keys));
      expect(expected.map((pairs) => pairs.length), [0, 0, 0, 1, 1, 1, 1]);

      for (var attempt = 0; attempt < 2; attempt++) {
        expect(encoded(await cache.load(keys)), expected);
      }
      expect(await cache.load(const []), isEmpty);
    });

    test(
      'derives a key once and never keeps one without a passphrase',
      () async {
        final first = await cache.load([protected, wrong, plain]);
        final second = await cache.load([protected, wrong, plain]);

        expect(identical(first[0].single, second[0].single), isTrue);
        expect(parsedKeys.where((key) => key == protected), hasLength(1));
        expect(parsedKeys.where((key) => key == wrong), hasLength(2));
        expect(parsedKeys.where((key) => key == plain), hasLength(2));
        expect(cache.debugLength, 1);
      },
    );

    test('never retains a failed identity', () async {
      expect((await cache.load([wrong])).single, isEmpty);
      expect(cache.debugLength, 0);
    });

    test('a reconnect does not extend the five-minute lifetime', () {
      fakeAsync((clock) {
        final valid = SSHKeyPair.fromPem(sshEd25519PrivateKey);
        final timed = SshIdentityCache(parse: (keys) async => [valid]);
        unawaited(timed.load([protected]));
        clock.elapse(const Duration(minutes: 4));
        expect(timed.debugLength, 1);
        unawaited(timed.load([protected]));
        clock.elapse(const Duration(minutes: 1));
        expect(timed.debugLength, 0);
      });
    });

    test('shares a running parse between connections', () async {
      final results = await Future.wait([
        cache.load([protected]),
        cache.load([protected]),
      ]);
      expect(parsedKeys, [protected]);
      expect(identical(results[0][0].single, results[1][0].single), isTrue);
    });

    test('forgets keys on clear, including one still being parsed', () async {
      final gate = Completer<void>();
      var calls = 0;
      final gated = SshIdentityCache(
        parse: (keys) async {
          calls++;
          await gate.future;
          return parseOpenSshPrivateKeys(keys);
        },
      );
      final loading = gated.load([protected]);
      gated.clear();
      gate.complete();

      expect((await loading).single, hasLength(1));
      expect(gated.debugLength, 0);
      await gated.load([protected]);
      expect(calls, 2);
    });

    test('tries again after a parse that failed unexpectedly', () async {
      var calls = 0;
      final failing = SshIdentityCache(
        parse: (keys) async => calls++ == 0
            ? throw StateError('isolate failed')
            : parseOpenSshPrivateKeys(keys),
      );
      await expectLater(failing.load([protected]), throwsStateError);
      expect(failing.debugLength, 0);
      expect((await failing.load([protected])).single, hasLength(1));
    });

    test('keeps a bounded number of recently used keys', () async {
      final batches = <List<(String, String?)>>[];
      final valid = SSHKeyPair.fromPem(sshEd25519PrivateKey);
      final bounded = SshIdentityCache(
        parse: (keys) async {
          batches.add(keys);
          return [for (final _ in keys) valid];
        },
      );
      for (var i = 0; i < SshIdentityCache.maxEntries; i++) {
        await bounded.load([('key $i', 'made-up')]);
      }
      await bounded.load([('key 0', 'made-up')]);
      await bounded.load([('one more', 'made-up')]);
      expect(bounded.debugLength, SshIdentityCache.maxEntries);

      batches.clear();
      await bounded.load([('key 0', 'made-up')]);
      expect(batches, isEmpty);
      await bounded.load([('key 1', 'made-up')]);
      expect(batches, hasLength(1));
    });

    test('is cleared when a saved key changes, is deleted or locks', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = KeyRepository(
        db,
        SecretEncryptionService.forTesting(),
        identityCache: cache,
      );
      final id = await repository.insert(
        SshKeysCompanion.insert(
          name: 'Key',
          keyType: 'ed25519',
          publicKey: '',
          privateKey: sshEd25519EncryptedPrivateKey,
          passphrase: const Value(sshKeyFixturePassphrase),
        ),
      );
      final key = (await repository.getById(id))!;

      for (final forget in [
        () async => repository.clearDecryptionCache(),
        () => repository.update(key.copyWith(name: 'Renamed')),
        () => repository.delete(id),
      ]) {
        await cache.load([protected]);
        expect(cache.debugLength, 1);
        await forget();
        expect(cache.debugLength, 0);
      }
    });
  });
}
