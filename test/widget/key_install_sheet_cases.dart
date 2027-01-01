// ignore_for_file: public_member_api_docs

import 'dart:async';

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
import 'package:monkeyssh/presentation/widgets/public_key_share_sheet.dart';

import '../helpers/mocks.dart';

const _publicKey =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICyzmuYFVXnOvGclmhCuS6X1QWypbVXqzlWgC5mOZJyp';
const _secondPublicKey =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJMcXnb+sWojKNyzFyh3SeoBK6kRU2FZdvOxMHyn9SFK';

class _StaticActiveSessionsNotifier extends ActiveSessionsNotifier {
  _StaticActiveSessionsNotifier(this._initial);

  final Map<int, SshConnectionState> _initial;

  @override
  Map<int, SshConnectionState> build() => _initial;
}

class _MutableActiveSessionsNotifier extends ActiveSessionsNotifier {
  _MutableActiveSessionsNotifier(this._initial);

  final Map<int, SshConnectionState> _initial;

  @override
  Map<int, SshConnectionState> build() => _initial;

  Map<int, SshConnectionState> get testState => state;

  set testState(Map<int, SshConnectionState> next) => state = next;
}

class _FakeInstallService extends AuthorizedKeyInstallService {
  _FakeInstallService(this.hosts)
    : super(
        hostRepository: hosts,
        connectKeyOnly: (_) async =>
            const SshConnectionResult(success: false, error: 'unused'),
      );

  final HostRepository hosts;
  AuthorizedKeyInstallOutcome outcome = AuthorizedKeyInstallOutcome.added;
  KeyLoginVerification verification = const KeyLoginVerification(success: true);
  Object? installError;
  Future<bool> Function(SshSession session, Host host)? sessionMatchesOverride;
  bool sharedFile = false;
  final installedKeyIds = <int>[];
  final verifiedKeyIds = <int>[];
  final switches = <({int hostId, int keyId, bool removePassword})>[];

  @override
  Future<bool> sessionMatchesSavedHost(SshSession session, Host host) {
    final override = sessionMatchesOverride;
    if (override != null) return override(session, host);
    return super.sessionMatchesSavedHost(session, host);
  }

  @override
  Future<AuthorizedKeyInstallOutcome> installKey(
    SshSession session,
    SshKey key, {
    bool forAdministrators = false,
  }) async {
    if (sharedFile && !forAdministrators) {
      return AuthorizedKeyInstallOutcome.confirmAdministrators;
    }
    expect(forAdministrators, sharedFile);
    installedKeyIds.add(key.id);
    // dartssh2's SSHError types are neither Exception nor Error, which is
    // exactly what this fake must reproduce.
    // ignore: only_throw_errors
    if (installError case final error?) throw error;
    return outcome;
  }

  final replacementSteps = <String>[];
  AuthorizedKeyInstallOutcome removalOutcome =
      AuthorizedKeyInstallOutcome.replaced;

  @override
  Future<AuthorizedKeyInstallOutcome> replaceConnectionKey(
    SshSession session,
    SshKey key, {
    required bool verified,
  }) async {
    replacementSteps.add(verified ? 'remove' : 'stage');
    if (verified) {
      expect(verifiedKeyIds, [key.id]);
      expect((await hosts.getById(verifiedHost!.id))?.keyId, key.id);
      return removalOutcome;
    }
    return outcome;
  }

  Host? verifiedHost;
  Future<void> Function(Host)? duringVerification;

  @override
  Future<KeyLoginVerification> verifyKeyOnlyLogin(
    SshSession session,
    SshKey key, {
    required Host savedHost,
  }) async {
    verifiedKeyIds.add(key.id);
    verifiedHost = savedHost;
    await duringVerification?.call(savedHost);
    return verification;
  }

  @override
  Future<SshSession?> reusableSessionFor(
    Host savedHost,
    Iterable<SshSession> sessions,
  ) async => sessions.firstOrNull;

  @override
  Future<bool> switchHostToKey(
    SshSession session,
    Host verified,
    SshKey key, {
    bool removePassword = false,
  }) async {
    if (replacementSteps.isNotEmpty || duringVerification != null) {
      return super.switchHostToKey(
        session,
        verified,
        key,
        removePassword: removePassword,
      );
    }
    switches.add((
      hostId: verified.id,
      keyId: key.id,
      removePassword: removePassword,
    ));
    return true;
  }
}

class _CountingKeyService extends KeyService {
  _CountingKeyService(this.keys) : super(keys);

  final KeyRepository keys;

  int generated = 0;
  SshKeyType? generatedType;
  Object? generateError;

  @override
  Future<SshKey?> generateKey({
    required String name,
    required SshKeyType keyType,
    String? passphrase,
    int kdfRounds = 16,
  }) async {
    if (generateError case final error?) {
      // Simulate storage or crypto failure escaping KeyService.generateKey.
      // ignore: only_throw_errors
      throw error;
    }
    generated++;
    generatedType = keyType;
    final key = SshKey(
      id: 40 + generated,
      name: name,
      keyType: 'ssh-ed25519',
      publicKey: _secondPublicKey,
      privateKey: 'PRIVATE',
      createdAt: DateTime(2026),
    );
    await keys.insert(key.toCompanion(false));
    return key;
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

Host _host({String? password = 'hunter2', int? keyId}) => Host(
  id: 1,
  label: 'build-box',
  hostname: 'build.example.com',
  port: 22,
  username: 'me',
  password: password,
  keyId: keyId,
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
  connectOnLaunch: false,
  requirePostQuantum: false,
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
      final secrets = SecretEncryptionService.forTesting();
      hosts = HostRepository(db, secrets);
      service = _FakeInstallService(hosts);
      session = MockSshSession();
      when(() => session.connectionId).thenReturn(1);
      when(() => session.hostId).thenReturn(5);
      when(() => session.remoteIsWindows).thenReturn(false);
      keyService = _CountingKeyService(KeyRepository(db, secrets));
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

    testWidgets('can generate and verify a post-quantum key during install', (
      tester,
    ) async {
      await pumpSheet(tester);
      await tester.tap(find.text('Generate a post-quantum key'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install Key'));
      await tester.pumpAndSettle();
      expect(keyService.generatedType, SshKeyType.mlDsa44Ed25519);
      expect(service.installedKeyIds, [41]);
      expect(service.verifiedKeyIds, [41]);
    });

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

    testWidgets(
      'Windows setup asks before granting shared administrator access',
      (tester) async {
        when(() => session.remoteIsWindows).thenReturn(true);
        service.sharedFile = true;
        await pumpSheet(tester);
        await tester.tap(find.text('Install Key'));
        await tester.pumpAndSettle();
        expect(find.textContaining('any administrator'), findsOneWidget);
        expect(service.installedKeyIds, isEmpty);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(service.installedKeyIds, isEmpty);
        expect(service.verifiedKeyIds, isEmpty);
        expect(service.switches, isEmpty);

        await tester.tap(find.text('Install Key'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add Key'));
        await tester.pumpAndSettle();
        expect(service.installedKeyIds, [9]);
        expect(service.verifiedKeyIds, [9]);
        await tester.tap(find.text('Keep Password'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            r'added to %ProgramData%\ssh\administrators_authorized_keys',
          ),
          findsOneWidget,
        );
      },
    );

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

    group('session authorizedKey mode', () {
      Future<void> pumpAuthorizedKeySheet(
        WidgetTester tester, {
        Host? host,
        List<SshKey>? keys,
        SshConnectionConfig? sessionConfig,
        bool remoteIsWindows = false,
        Map<int, SshConnectionState>? activeSessionStates,
      }) async {
        final targetHost = host ?? _host(password: null);
        final storedKeys =
            keys ??
            [
              SshKey(
                id: 9,
                name: 'Laptop key',
                keyType: 'ssh-ed25519',
                publicKey: _publicKey,
                privateKey: 'PRIVATE',
                createdAt: DateTime(2026),
              ),
            ];
        await tester.runAsync(() async {
          for (final key in storedKeys) {
            await keyService.keys.insert(key.toCompanion(false));
          }
          await hosts.insert(
            HostsCompanion.insert(
              label: targetHost.label,
              hostname: targetHost.hostname,
              port: Value(targetHost.port),
              username: targetHost.username,
              password: Value(targetHost.password),
              keyId: Value(targetHost.keyId),
            ),
          );
        });
        when(() => session.remoteIsWindows).thenReturn(remoteIsWindows);
        when(() => session.config).thenReturn(
          sessionConfig ??
              SshConnectionConfig(
                hostname: targetHost.hostname,
                port: targetHost.port,
                username: targetHost.username,
              ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              hostRepositoryProvider.overrideWithValue(hosts),
              keyRepositoryProvider.overrideWithValue(keyService.keys),
              allKeysProvider.overrideWith((ref) => Stream.value(storedKeys)),
              keyServiceProvider.overrideWithValue(keyService),
              authorizedKeyInstallServiceProvider.overrideWithValue(service),
              sshServiceProvider.overrideWithValue(_FakeSshService(session)),
              if (activeSessionStates != null)
                activeSessionsProvider.overrideWith(
                  () => _StaticActiveSessionsNotifier(activeSessionStates),
                ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: KeyInstallSheet(
                  host: targetHost,
                  session: session,
                  mode: KeyInstallMode.authorizedKey,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final replaceSwitch = find.byKey(const Key('key-install-replace-switch'));
      final updateSwitch = find.byKey(
        const Key('key-install-update-host-switch'),
      );

      Future<void> tapVisible(WidgetTester tester, Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      testWidgets(
        'offers replacement only for a different authenticated key and resets consent',
        (tester) async {
          when(() => session.authenticatedPublicKey)
              .thenReturn(_secondPublicKey);
          await pumpAuthorizedKeySheet(tester);
          expect(tester.widget<SwitchListTile>(replaceSwitch).value, isFalse);
          await tapVisible(tester, replaceSwitch);
          expect(find.text('Replace & Use Key'), findsOneWidget);
          await tapVisible(tester, updateSwitch);
          expect(replaceSwitch, findsNothing);
          await tapVisible(tester, updateSwitch);
          expect(tester.widget<SwitchListTile>(replaceSwitch).value, isFalse);
          await tapVisible(tester, replaceSwitch);
          await tapVisible(tester, find.text('Generate a new Ed25519 key'));
          expect(tester.widget<SwitchListTile>(replaceSwitch).value, isFalse);
          await tester.tap(find.text('Install & Use Key'));
          await tester.pumpAndSettle();
          expect(service.installedKeyIds, [41]);
          expect(service.replacementSteps, isEmpty);
        },
      );

      testWidgets('replaces a saved key only after verifying and switching', (
        tester,
      ) async {
        when(() => session.authenticatedPublicKey).thenReturn(_publicKey);
        await pumpAuthorizedKeySheet(
          tester,
          host: _host(password: null, keyId: 9),
        );
        expect(replaceSwitch, findsNothing);
        await tapVisible(tester, find.text('Generate a new Ed25519 key'));
        expect(find.textContaining('remove Laptop key'), findsOneWidget);
        await tapVisible(tester, replaceSwitch);
        await tester.tap(find.text('Replace & Use Key'));
        await tester.pumpAndSettle();
        expect(service.replacementSteps, ['stage', 'remove']);
        expect(service.installedKeyIds, isEmpty);
        expect(
          find.text('replaced key in ~/.ssh/authorized_keys'),
          findsOneWidget,
        );
      });

      for (final replace in [false, true]) {
        testWidgets(
          'a policy change during verification keeps the old login (replace $replace)',
          (tester) async {
            when(() => session.authenticatedPublicKey).thenReturn(_publicKey);
            await pumpAuthorizedKeySheet(
              tester,
              host: _host(password: null, keyId: 9),
            );
            service.duringVerification = (host) async {
              await hosts.updateFields(
                host.id,
                const HostsCompanion(requirePostQuantum: Value(true)),
              );
            };
            await tapVisible(tester, find.text('Generate a new Ed25519 key'));
            if (replace) await tapVisible(tester, replaceSwitch);
            await tapVisible(
              tester,
              find.text(replace ? 'Replace & Use Key' : 'Install & Use Key'),
            );
            expect(service.verifiedKeyIds, [41]);
            final saved = await tester.runAsync(() => hosts.getById(1));
            expect(saved!.requirePostQuantum, isTrue);
            expect(saved.keyId, 9);
            expect(service.replacementSteps, replace ? ['stage'] : isEmpty);
            expect(find.text('Try Again'), findsOneWidget);
          },
        );
      }

      testWidgets('never removes the connection key when verification fails', (
        tester,
      ) async {
        when(() => session.authenticatedPublicKey).thenReturn(_secondPublicKey);
        service.verification = const KeyLoginVerification(success: false);
        await pumpAuthorizedKeySheet(tester);
        await tapVisible(tester, replaceSwitch);
        await tester.tap(find.text('Replace & Use Key'));
        await tester.pumpAndSettle();
        expect(service.replacementSteps, ['stage']);
        expect(service.switches, isEmpty);
        expect(find.text('Try Again'), findsOneWidget);
      });

      testWidgets('a host edit during verification keeps the old entry', (
        tester,
      ) async {
        var checks = 0;
        service.sessionMatchesOverride = (_, _) async => ++checks == 1;
        when(() => session.authenticatedPublicKey).thenReturn(_secondPublicKey);
        await pumpAuthorizedKeySheet(tester);
        await tapVisible(tester, replaceSwitch);
        await tester.tap(find.text('Replace & Use Key'));
        await tester.pumpAndSettle();
        expect(service.verifiedKeyIds, [9]);
        expect(service.replacementSteps, ['stage']);
        expect(service.switches, isEmpty);
        expect(
          find.textContaining('previous key wasn’t removed'),
          findsOneWidget,
        );
      });

      testWidgets(
        'a host edit during the final session check prevents removal',
        (tester) async {
          var checks = 0;
          service.sessionMatchesOverride = (_, host) async {
            if (++checks == 2) {
              await hosts.updateFields(
                host.id,
                const HostsCompanion(username: Value('changed')),
              );
            }
            return true;
          };
          when(() => session.authenticatedPublicKey)
              .thenReturn(_secondPublicKey);
          await pumpAuthorizedKeySheet(tester);
          await tapVisible(tester, replaceSwitch);
          await tester.tap(find.text('Replace & Use Key'));
          await tester.pumpAndSettle();
          expect(service.replacementSteps, ['stage']);
          expect(service.switches, isEmpty);
          expect(
            find.textContaining('previous key wasn’t removed'),
            findsOneWidget,
          );
        },
      );

      testWidgets('deleting the verified key prevents remote removal', (
        tester,
      ) async {
        var checks = 0;
        service.sessionMatchesOverride = (_, _) async {
          if (++checks == 2) {
            await keyService.keys.delete(9);
          }
          return true;
        };
        when(() => session.authenticatedPublicKey).thenReturn(_secondPublicKey);
        await pumpAuthorizedKeySheet(tester);
        await tapVisible(tester, replaceSwitch);
        await tester.tap(find.text('Replace & Use Key'));
        await tester.pumpAndSettle();
        expect(service.replacementSteps, ['stage']);
        expect(
          find.textContaining('previous key wasn’t removed'),
          findsOneWidget,
        );
        final saved = await tester.runAsync(() => hosts.getById(1));
        expect(saved!.keyId, isNull);
      });

      testWidgets('reports incomplete removal separately from login failure', (
        tester,
      ) async {
        when(() => session.authenticatedPublicKey).thenReturn(_secondPublicKey);
        service.removalOutcome = AuthorizedKeyInstallOutcome.cannotReplace;
        await pumpAuthorizedKeySheet(tester);
        await tapVisible(tester, replaceSwitch);
        await tester.tap(find.text('Replace & Use Key'));
        await tester.pumpAndSettle();
        expect(service.replacementSteps, ['stage', 'remove']);
        expect(find.textContaining('Couldn’t confirm removal'), findsOneWidget);
        expect(find.text('Add the Key by Hand'), findsNothing);
      });

      testWidgets(
        'installs over the live session and updates host when toggle is on',
        (tester) async {
          await pumpAuthorizedKeySheet(tester);

          expect(find.text('Install Authorized Key'), findsOneWidget);
          expect(replaceSwitch, findsNothing);
          expect(find.text('build-box · me@build.example.com'), findsOneWidget);
          expect(find.text('Use this key for build-box'), findsOneWidget);
          expect(find.text('Install & Use Key'), findsOneWidget);

          await tester.tap(find.text('Install & Use Key'));
          await tester.pumpAndSettle();

          expect(service.installedKeyIds, [9]);
          expect(service.verifiedKeyIds, [9]);
          expect(service.switches, [
            (hostId: 1, keyId: 9, removePassword: false),
          ]);
          expect(
            find.text('This host now signs in with Laptop key.'),
            findsOneWidget,
          );
          expect(find.text('added to ~/.ssh/authorized_keys'), findsOneWidget);
        },
      );

      testWidgets('installs only when update host toggle is turned off', (
        tester,
      ) async {
        await pumpAuthorizedKeySheet(tester, host: _host());

        await tester.tap(
          find.byKey(const Key('key-install-update-host-switch')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Install Key'), findsOneWidget);
        expect(find.text('Install & Use Key'), findsNothing);

        await tester.tap(find.text('Install Key'));
        await tester.pumpAndSettle();

        expect(service.installedKeyIds, [9]);
        expect(service.verifiedKeyIds, isEmpty);
        expect(service.switches, isEmpty);
        expect(
          find.text('Laptop key added to authorized_keys.'),
          findsOneWidget,
        );
        expect(
          find.text('build-box still signs in with its saved password.'),
          findsOneWidget,
        );
      });

      testWidgets(
        'defaults to another key, badges current host key, and skips host '
        'update when current key is selected',
        (tester) async {
          final currentKey = SshKey(
            id: 9,
            name: 'Laptop key',
            keyType: 'ssh-ed25519',
            publicKey: _publicKey,
            privateKey: 'PRIVATE',
            createdAt: DateTime(2026, 2),
          );
          final secondKey = SshKey(
            id: 10,
            name: 'Workstation key',
            keyType: 'ssh-ed25519',
            publicKey: _secondPublicKey,
            privateKey: 'PRIVATE-2',
            createdAt: DateTime(2026),
          );
          await pumpAuthorizedKeySheet(
            tester,
            host: _host(password: null, keyId: 9),
            keys: [secondKey, currentKey],
          );

          expect(replaceSwitch, findsNothing);
          // The non-current key is selected by default so rotating is one tap.
          expect(find.text('current'), findsOneWidget);
          expect(find.text('Install & Use Key'), findsOneWidget);
          expect(
            find.textContaining('switches from Laptop key'),
            findsOneWidget,
          );

          // Selecting the already-configured host key hides the switch and
          // installs into authorized_keys without modifying the host.
          await tester.tap(find.text('Laptop key'));
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('key-install-update-host-switch')),
            findsNothing,
          );
          expect(find.text('Already selected on build-box'), findsOneWidget);
          expect(find.text('Install Key'), findsOneWidget);

          await tester.tap(find.text('Install Key'));
          await tester.pumpAndSettle();

          expect(service.installedKeyIds, [9]);
          expect(service.verifiedKeyIds, isEmpty);
          expect(service.switches, isEmpty);
          expect(
            find.text('build-box is already configured to use this key.'),
            findsOneWidget,
          );
        },
      );

      testWidgets('key rotation names previous key if verification fails', (
        tester,
      ) async {
        service.verification = const KeyLoginVerification(
          success: false,
          error: 'Authentication failed',
        );
        final currentKey = SshKey(
          id: 9,
          name: 'Laptop key',
          keyType: 'ssh-ed25519',
          publicKey: _publicKey,
          privateKey: 'PRIVATE',
          createdAt: DateTime(2026),
        );
        final nextKey = SshKey(
          id: 10,
          name: 'Backup key',
          keyType: 'ssh-ed25519',
          publicKey: _secondPublicKey,
          privateKey: 'PRIVATE-2',
          createdAt: DateTime(2026, 2),
        );
        await pumpAuthorizedKeySheet(
          tester,
          host: _host(password: null, keyId: 9),
          keys: [currentKey, nextKey],
        );

        await tester.tap(find.text('Install & Use Key'));
        await tester.pumpAndSettle();

        expect(service.installedKeyIds, [10]);
        expect(service.switches, isEmpty);
        expect(
          find.textContaining('so build-box still uses Laptop key.'),
          findsOneWidget,
        );
        expect(find.textContaining('password'), findsNothing);
      });

      testWidgets(
        'disables host update when live session endpoint differs from saved host',
        (tester) async {
          await pumpAuthorizedKeySheet(
            tester,
            host: _host(password: null),
            sessionConfig: const SshConnectionConfig(
              hostname: 'build.example.com',
              port: 22,
              username: 'deploy',
            ),
          );

          expect(
            find.text('build-box · deploy@build.example.com'),
            findsOneWidget,
          );
          expect(
            find.byKey(const Key('key-install-update-host-switch')),
            findsNothing,
          );
          expect(
            find.textContaining('Host login settings changed since connecting'),
            findsOneWidget,
          );
          expect(find.text('Install Key'), findsOneWidget);

          await tester.tap(find.text('Install Key'));
          await tester.pumpAndSettle();

          expect(service.installedKeyIds, [9]);
          expect(service.verifiedKeyIds, isEmpty);
          expect(service.switches, isEmpty);
        },
      );

      testWidgets(
        'Windows Generate & Share Key stays retryable after an error',
        (tester) async {
          keyService.generateError = StateError('keychain unavailable');
          await pumpAuthorizedKeySheet(
            tester,
            remoteIsWindows: true,
            keys: const [],
          );
          await tapVisible(tester, find.text('Generate & Share Key'));
          expect(
            find.text('Couldn’t generate a key. Try again.'),
            findsOneWidget,
          );
          expect(
            tester
                .widget<FilledButton>(find.byType(FilledButton).first)
                .onPressed,
            isNotNull,
          );
        },
      );

      testWidgets('Windows sessions can install and verify a key', (
        tester,
      ) async {
        when(() => session.authenticatedPublicKey).thenReturn(_secondPublicKey);
        await pumpAuthorizedKeySheet(tester, remoteIsWindows: true);
        expect(updateSwitch, findsOneWidget);
        expect(replaceSwitch, findsNothing);
        await tapVisible(tester, find.text('Install & Use Key'));
        expect(service.installedKeyIds, [9]);
        expect(service.verifiedKeyIds, [9]);
        expect(service.switches.single.keyId, 9);
        expect(
          find.text(r'added to %USERPROFILE%\.ssh\authorized_keys'),
          findsOneWidget,
        );
      });

      testWidgets(
        'Windows keeps manual instructions when the saved login changed',
        (tester) async {
          await pumpAuthorizedKeySheet(tester, remoteIsWindows: true);
          service.sessionMatchesOverride = (_, _) async => false;
          await tapVisible(tester, find.text('Install & Use Key'));
          expect(service.installedKeyIds, isEmpty);
          await tapVisible(tester, find.text('Add the Key by Hand'));
          expect(
            find.textContaining('administrators_authorized_keys'),
            findsOneWidget,
          );
          expect(find.text('Copy Command'), findsNothing);
        },
      );

      testWidgets('Windows install failures still offer manual sharing', (
        tester,
      ) async {
        service.outcome = AuthorizedKeyInstallOutcome.fileNotWritable;
        await pumpAuthorizedKeySheet(tester, remoteIsWindows: true);
        await tapVisible(tester, updateSwitch);
        await tapVisible(tester, find.text('Install Key'));
        expect(
          find.textContaining(r'%USERPROFILE%\.ssh\authorized_keys'),
          findsOneWidget,
        );
        expect(service.verifiedKeyIds, isEmpty);
        await tapVisible(tester, find.text('Add the Key by Hand'));
        expect(find.byType(PublicKeyShareSheet), findsOneWidget);
        expect(find.text('Share Install Command'), findsNothing);
        expect(find.text('Copy Command'), findsNothing);
      });

      testWidgets(
        'stale jump-host match result cannot overwrite a newer direct match',
        (tester) async {
          final jumpCheck = Completer<bool>();
          service.sessionMatchesOverride = (_, _) => jumpCheck.future;
          final hostController = StreamController<Host?>.broadcast();
          addTearDown(hostController.close);

          final jumpHost = _host(password: null)
              .copyWith(jumpHostId: const Value(99));
          final directHost = _host(password: null);

          when(() => session.remoteIsWindows).thenReturn(false);
          when(() => session.config).thenReturn(
            const SshConnectionConfig(
              hostname: 'build.example.com',
              port: 22,
              username: 'me',
            ),
          );

          final savedKey = SshKey(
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
                hostByIdProvider(1).overrideWith((_) => hostController.stream),
                keyRepositoryProvider.overrideWithValue(
                  KeyRepository(db, SecretEncryptionService.forTesting()),
                ),
                allKeysProvider.overrideWith((_) => Stream.value([savedKey])),
                keyServiceProvider.overrideWithValue(keyService),
                authorizedKeyInstallServiceProvider.overrideWithValue(service),
                sshServiceProvider.overrideWithValue(_FakeSshService(session)),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: KeyInstallSheet(
                    host: jumpHost,
                    session: session,
                    mode: KeyInstallMode.authorizedKey,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          // Host switches to direct endpoint matching session while the old
          // jump-host check is still pending.
          hostController.add(directHost);
          await tester.pump();

          // Stale check finishes with false; it must be ignored.
          jumpCheck.complete(false);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('key-install-update-host-switch')),
            findsOneWidget,
          );
          expect(find.text('Install & Use Key'), findsOneWidget);
        },
      );

      testWidgets(
        'rechecks session match when an ancestor jump host endpoint changes',
        (tester) async {
          final allHostsController = StreamController<List<Host>>.broadcast();
          addTearDown(allHostsController.close);

          var matchResult = false;
          service.sessionMatchesOverride = (_, _) async => matchResult;

          final jumpHostV1 = _host(password: null).copyWith(
            id: 2,
            label: 'bastion',
            hostname: 'old-jump.example.com',
            username: 'jumper',
          );
          final jumpHostV2 = jumpHostV1.copyWith(
            hostname: 'new-jump.example.com',
          );
          final targetHost = _host(password: null)
              .copyWith(jumpHostId: const Value(2));

          when(() => session.remoteIsWindows).thenReturn(false);
          when(() => session.config).thenReturn(
            const SshConnectionConfig(
              hostname: 'build.example.com',
              port: 22,
              username: 'me',
              jumpHost: SshConnectionConfig(
                hostname: 'new-jump.example.com',
                port: 22,
                username: 'jumper',
              ),
            ),
          );

          final savedKey = SshKey(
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
                hostByIdProvider(1)
                    .overrideWith((_) => Stream.value(targetHost)),
                allHostsProvider.overrideWith((_) => allHostsController.stream),
                keyRepositoryProvider.overrideWithValue(
                  KeyRepository(db, SecretEncryptionService.forTesting()),
                ),
                allKeysProvider.overrideWith((_) => Stream.value([savedKey])),
                keyServiceProvider.overrideWithValue(keyService),
                authorizedKeyInstallServiceProvider.overrideWithValue(service),
                sshServiceProvider.overrideWithValue(_FakeSshService(session)),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: KeyInstallSheet(
                    host: targetHost,
                    session: session,
                    mode: KeyInstallMode.authorizedKey,
                  ),
                ),
              ),
            ),
          );
          allHostsController.add([targetHost, jumpHostV1]);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('key-install-update-host-switch')),
            findsNothing,
          );

          // Ancestor jump host is updated to match the live session; target's
          // jumpHostId did not change, so observing allHosts must recheck.
          matchResult = true;
          allHostsController.add([targetHost, jumpHostV2]);
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('key-install-update-host-switch')),
            findsOneWidget,
          );
          expect(find.text('Install & Use Key'), findsOneWidget);
        },
      );

      testWidgets(
        'restrictedCopy Generate a New Key is disabled when session closes',
        (tester) async {
          service.outcome = AuthorizedKeyInstallOutcome.restrictedCopy;
          late _MutableActiveSessionsNotifier sessionsNotifier;
          final targetHost = _host(password: null);
          final savedKey = SshKey(
            id: 9,
            name: 'Laptop key',
            keyType: 'ssh-ed25519',
            publicKey: _publicKey,
            privateKey: 'PRIVATE',
            createdAt: DateTime(2026),
          );
          await tester.runAsync(
            () => hosts.insert(
              HostsCompanion.insert(
                label: targetHost.label,
                hostname: targetHost.hostname,
                port: Value(targetHost.port),
                username: targetHost.username,
              ),
            ),
          );
          when(() => session.remoteIsWindows).thenReturn(false);
          when(() => session.config).thenReturn(
            SshConnectionConfig(
              hostname: targetHost.hostname,
              port: targetHost.port,
              username: targetHost.username,
            ),
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                databaseProvider.overrideWithValue(db),
                hostRepositoryProvider.overrideWithValue(hosts),
                keyRepositoryProvider.overrideWithValue(
                  KeyRepository(db, SecretEncryptionService.forTesting()),
                ),
                allKeysProvider.overrideWith((_) => Stream.value([savedKey])),
                keyServiceProvider.overrideWithValue(keyService),
                authorizedKeyInstallServiceProvider.overrideWithValue(service),
                sshServiceProvider.overrideWithValue(_FakeSshService(session)),
                activeSessionsProvider.overrideWith(
                  () => sessionsNotifier = _MutableActiveSessionsNotifier({
                    1: SshConnectionState.connected,
                  }),
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: KeyInstallSheet(
                    host: targetHost,
                    session: session,
                    mode: KeyInstallMode.authorizedKey,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          await tester.tap(find.text('Install & Use Key'));
          await tester.pumpAndSettle();
          expect(find.text('Generate a New Key'), findsOneWidget);

          sessionsNotifier.testState = {1: SshConnectionState.disconnected};
          await tester.pumpAndSettle();

          final retryButton = tester.widget<OutlinedButton>(
            find.ancestor(
              of: find.text('Generate a New Key'),
              matching: find.byType(OutlinedButton),
            ),
          );
          expect(retryButton.onPressed, isNull);
          expect(keyService.generated, 0);
        },
      );

      testWidgets(
        'disconnected live session shows alert banner and disables install',
        (tester) async {
          await pumpAuthorizedKeySheet(
            tester,
            activeSessionStates: const {1: SshConnectionState.disconnected},
          );

          expect(find.textContaining('Connection closed'), findsOneWidget);
          final button = tester.widget<FilledButton>(
            find.byType(FilledButton).first,
          );
          expect(button.onPressed, isNull);
        },
      );

      testWidgets(
        'alreadyPresent in install-only mode reports key is already authorized',
        (tester) async {
          service.outcome = AuthorizedKeyInstallOutcome.alreadyPresent;
          await pumpAuthorizedKeySheet(tester, host: _host(password: null));

          await tester.tap(
            find.byKey(const Key('key-install-update-host-switch')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Install Key'));
          await tester.pumpAndSettle();

          expect(
            find.text('Laptop key is already authorized.'),
            findsOneWidget,
          );
          expect(
            find.text('already in ~/.ssh/authorized_keys'),
            findsOneWidget,
          );
        },
      );

      testWidgets('generates a new key and updates host when toggle is on', (
        tester,
      ) async {
        await pumpAuthorizedKeySheet(
          tester,
          host: _host(password: null),
          keys: const [],
        );

        expect(find.text('Install & Use Key'), findsOneWidget);
        await tester.tap(find.text('Install & Use Key'));
        await tester.pumpAndSettle();

        expect(keyService.generated, 1);
        expect(service.installedKeyIds, [41]);
        expect(service.verifiedKeyIds, [41]);
        expect(service.switches, [
          (hostId: 1, keyId: 41, removePassword: false),
        ]);
      });
    });
  });
}
