// ignore_for_file: public_member_api_docs

import 'package:collection/collection.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/authorized_key_install_service.dart';
import 'package:monkeyssh/domain/services/key_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/widgets/key_install_sheet.dart';

import '../helpers/mocks.dart';

const _publicKey =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICyzmuYFVXnOvGclmhCuS6X1QWypbVXqzlWgC5mOZJyp';

class _FakeInstallService extends AuthorizedKeyInstallService {
  _FakeInstallService(HostRepository hosts)
    : super(
        hostRepository: hosts,
        connectKeyOnly: (_) async =>
            const SshConnectionResult(success: false, error: 'unused'),
      );

  AuthorizedKeyInstallOutcome outcome = AuthorizedKeyInstallOutcome.added;
  KeyLoginVerification verification = const KeyLoginVerification(success: true);
  Object? installError;
  final installedKeyIds = <int>[];
  final switches = <({int hostId, int keyId, bool removePassword})>[];

  @override
  Future<AuthorizedKeyInstallOutcome> installKey(
    SshSession session,
    SshKey key,
  ) async {
    installedKeyIds.add(key.id);
    // dartssh2's SSHError types are neither Exception nor Error, which is
    // exactly what this fake must reproduce.
    // ignore: only_throw_errors
    if (installError case final error?) throw error;
    return outcome;
  }

  Host? verifiedHost;

  @override
  Future<KeyLoginVerification> verifyKeyOnlyLogin(
    SshSession session,
    SshKey key, {
    required Host savedHost,
  }) async {
    verifiedHost = savedHost;
    return verification;
  }

  @override
  Future<SshSession?> reusableSessionFor(
    Host savedHost,
    Iterable<SshSession> sessions,
  ) async => sessions.firstOrNull;

  @override
  Future<void> switchHostToKey(
    int hostId,
    int keyId, {
    required bool removePassword,
  }) async => switches.add((
    hostId: hostId,
    keyId: keyId,
    removePassword: removePassword,
  ));
}

class _CountingKeyService extends KeyService {
  _CountingKeyService(super.keyRepository);

  int generated = 0;

  @override
  Future<SshKey?> generateKey({
    required String name,
    required SshKeyType keyType,
    String? passphrase,
    int kdfRounds = 16,
  }) async {
    generated++;
    return SshKey(
      id: 40 + generated,
      name: name,
      keyType: 'ssh-ed25519',
      publicKey: _publicKey,
      privateKey: 'PRIVATE',
      createdAt: DateTime(2026),
    );
  }
}

class _FakeSshService extends SshService {
  _FakeSshService(this.session);

  final SshSession session;

  @override
  List<SshSession> getSessionsForHost(int hostId) => [session];

  @override
  SshSession? getSession(int connectionId) => session;
}

Host _host() => Host(
  id: 1,
  label: 'build-box',
  hostname: 'build.example.com',
  port: 22,
  username: 'me',
  password: 'hunter2',
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  lastConnectedAt: DateTime(2026, 10),
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: false,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
);

/// Registers tests from key_install_sheet_test.dart.
void registerWidgetKeyInstallSheetTests() {
  group('key_install_sheet', () {
    late AppDatabase db;
    late HostRepository hosts;
    late _FakeInstallService service;
    late MockSshSession session;
    late _CountingKeyService keyService;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      hosts = HostRepository(db, SecretEncryptionService.forTesting());
      service = _FakeInstallService(hosts);
      session = MockSshSession();
      when(() => session.connectionId).thenReturn(1);
      when(() => session.hostId).thenReturn(5);
      keyService = _CountingKeyService(
        KeyRepository(db, SecretEncryptionService.forTesting()),
      );
    });

    tearDown(() => db.close());

    Future<void> pumpSheet(
      WidgetTester tester, {
      bool withSavedKey = true,
    }) async {
      // The flow re-reads the host as saved now, so it must exist.
      await tester.runAsync(
        () => hosts.insert(
          HostsCompanion.insert(
            label: 'build-box',
            hostname: 'build.example.com',
            username: 'me',
            password: const Value('hunter2'),
          ),
        ),
      );
      final key = SshKey(
        id: 9,
        name: 'Laptop key',
        keyType: 'ssh-ed25519',
        publicKey: _publicKey,
        privateKey: 'PRIVATE',
        createdAt: DateTime(2026),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            hostRepositoryProvider.overrideWithValue(hosts),
            keyRepositoryProvider.overrideWithValue(
              KeyRepository(db, SecretEncryptionService.forTesting()),
            ),
            allKeysProvider.overrideWith(
              (ref) => Stream.value([if (withSavedKey) key]),
            ),
            keyServiceProvider.overrideWithValue(keyService),
            authorizedKeyInstallServiceProvider.overrideWithValue(service),
            sshServiceProvider.overrideWithValue(_FakeSshService(session)),
          ],
          child: MaterialApp(
            home: Scaffold(body: KeyInstallSheet(host: _host())),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('installs, verifies, then removes the password', (
      tester,
    ) async {
      await pumpSheet(tester);

      expect(find.text('Key Login'), findsOneWidget);
      expect(find.text('Laptop key'), findsOneWidget);
      expect(find.text('Generate a new Ed25519 key'), findsOneWidget);

      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(service.installedKeyIds, [9]);
      expect(service.verifiedHost?.username, 'me');
      expect(service.switches, [(hostId: 1, keyId: 9, removePassword: false)]);
      expect(find.text('Remove the saved password?'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Reconnect with only the key, done'),
        findsOneWidget,
      );

      await tester.tap(find.text('Remove Password'));
      await tester.pumpAndSettle();

      expect(service.switches.last, (
        hostId: 1,
        keyId: 9,
        removePassword: true,
      ));
      expect(
        find.text('This host now signs in with Laptop key.'),
        findsOneWidget,
      );
      expect(find.text('No password is saved for it.'), findsOneWidget);
    });

    testWidgets('keeping the password leaves it as a fallback', (tester) async {
      await pumpSheet(tester);
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep Password'));
      await tester.pumpAndSettle();

      expect(service.switches, hasLength(1));
      expect(
        find.text('The saved password is kept as a fallback.'),
        findsOneWidget,
      );
    });

    testWidgets('a rejected key keeps the password and offers manual setup', (
      tester,
    ) async {
      service.verification = const KeyLoginVerification(
        success: false,
        error: 'Authentication failed: All authentication methods failed',
      );
      await pumpSheet(tester);
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(service.switches, isEmpty);
      expect(
        find.textContaining('the host still uses the password'),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('Reconnect with only the key, failed'),
        findsOneWidget,
      );
      expect(find.text('Add the Key by Hand'), findsOneWidget);
      expect(find.text('Try Again'), findsOneWidget);
    });

    testWidgets('a restricted existing copy explains itself and stops', (
      tester,
    ) async {
      service.outcome = AuthorizedKeyInstallOutcome.restrictedCopy;
      await pumpSheet(tester);
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(find.textContaining('with restrictions'), findsOneWidget);
      expect(service.switches, isEmpty);
      // sshd would keep using the restricted line, so adding the same key by
      // hand can't help; offer a fresh key instead.
      expect(find.text('Add the Key by Hand'), findsNothing);
      expect(find.text('Generate a New Key'), findsOneWidget);
    });

    testWidgets('an SSH error during install offers Try Again', (tester) async {
      // dartssh2's errors are neither Exception nor Error; a dead reused
      // session throws one from execute.
      service.installError = SSHStateError('SSH connection closed');
      await pumpSheet(tester);
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(
        find.text('Couldn’t run the install command on the server.'),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('Add the key to authorized_keys, failed'),
        findsOneWidget,
      );
      expect(find.text('Try Again'), findsOneWidget);
      expect(service.switches, isEmpty);
    });

    testWidgets('a retry reuses the key the failed attempt generated', (
      tester,
    ) async {
      service.verification = const KeyLoginVerification(
        success: false,
        error: 'Authentication failed',
      );
      await pumpSheet(tester, withSavedKey: false);

      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();
      expect(find.text('Authentication failed'), findsOneWidget);
      await tester.tap(find.text('Try Again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(keyService.generated, 1);
      expect(service.installedKeyIds, [41, 41]);
    });

    testWidgets('a failed install explains why and stops', (tester) async {
      service.outcome = AuthorizedKeyInstallOutcome.fileNotWritable;
      await pumpSheet(tester);
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();

      expect(
        find.text('Couldn’t write ~/.ssh/authorized_keys on the server.'),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('Reconnect with only the key, waiting'),
        findsOneWidget,
      );
      expect(service.switches, isEmpty);
    });
  });
}
