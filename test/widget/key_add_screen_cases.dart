import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/key_service.dart';
import 'package:monkeyssh/presentation/screens/key_add_screen.dart';
import 'package:monkeyssh/presentation/screens/ssh_key_validation.dart';

class _MockKeyService extends Mock implements KeyService {}

// KeyService is mocked; only the form's PEM envelope check needs to pass.
const _privateKeyFixture =
    '-----BEGIN TEST FIXTURE-----\n-----END TEST FIXTURE-----';

/// Registers tests from key_add_screen_test.dart.
void registerWidgetKeyAddScreenTests() {
  group('key_add_screen', () {
    testWidgets('generates a hybrid key with the chosen passphrase', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final service = _MockKeyService();
      Future<SshKey?> submit() => service.generateKey(
        name: 'Hybrid',
        keyType: SshKeyType.mlDsa44Ed25519,
        passphrase: 'test',
      );
      when(submit).thenAnswer((_) async => null);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [keyServiceProvider.overrideWithValue(service)],
          child: const MaterialApp(home: KeyAddScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('ML-DSA'));
      await tester.pumpAndSettle();
      expect(find.textContaining('OpenSSH 10.6'), findsOneWidget);
      expect(find.text('RSA Key Size'), findsNothing);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Key Name'),
        'Hybrid',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Passphrase (optional)'),
        'test',
      );
      await tester.tap(find.text('Generate Key'));
      await tester.pumpAndSettle();
      verify(submit).called(1);
      expect(tester.takeException(), isNull);
    });

    for (final importing in [false, true]) {
      for (final name in ['   ', 'x' * 256]) {
        testWidgets(
          '${importing ? 'import' : 'generation'} rejects invalid key name length ${name.length}',
          (tester) async {
            await tester.binding.setSurfaceSize(const Size(800, 1200));
            addTearDown(() => tester.binding.setSurfaceSize(null));
            final db = AppDatabase.forTesting(NativeDatabase.memory());
            addTearDown(db.close);
            final service = _MockKeyService();
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  databaseProvider.overrideWithValue(db),
                  keyServiceProvider.overrideWithValue(service),
                ],
                child: MaterialApp(
                  home: KeyAddScreen(initialTabIndex: importing ? 1 : 0),
                ),
              ),
            );
            await tester.pumpAndSettle();
            await tester.enterText(
              find.widgetWithText(TextFormField, 'Key Name'),
              name,
            );
            if (importing) {
              await tester.enterText(
                find.widgetWithText(TextFormField, 'Private Key (PEM format)'),
                _privateKeyFixture,
              );
            }
            final submit = find.text(importing ? 'Import Key' : 'Generate Key');
            expect(submit.hitTestable(), findsOneWidget);
            await tester.tap(submit);
            await tester.pump();
            await tester.ensureVisible(
              find.widgetWithText(TextFormField, 'Key Name'),
            );
            expect(
              find.text(
                name.trim().isEmpty
                    ? 'Please enter a name'
                    : 'Name must be 255 characters or fewer',
              ),
              findsOneWidget,
            );
            verifyZeroInteractions(service);
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }

      testWidgets(
        '${importing ? 'import' : 'generation'} accepts a trimmed 255-character name',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(800, 1200));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final service = _MockKeyService();
          final name = 'x' * 255;
          Future<SshKey?> submitKey() => importing
              ? service.importKey(name: name, privateKeyPem: _privateKeyFixture)
              : service.generateKey(name: name, keyType: SshKeyType.ed25519);
          when(submitKey).thenAnswer((_) async => null);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                databaseProvider.overrideWithValue(db),
                keyServiceProvider.overrideWithValue(service),
              ],
              child: MaterialApp(
                home: KeyAddScreen(initialTabIndex: importing ? 1 : 0),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.enterText(
            find.widgetWithText(TextFormField, 'Key Name'),
            ' $name ',
          );
          if (importing) {
            await tester.enterText(
              find.widgetWithText(TextFormField, 'Private Key (PEM format)'),
              _privateKeyFixture,
            );
          }
          final submit = find.text(importing ? 'Import Key' : 'Generate Key');
          await tester.ensureVisible(submit);
          await tester.tap(submit);
          await tester.pumpAndSettle();
          verify(submitKey).called(1);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );

      testWidgets(
        '${importing ? 'import' : 'generation'} completes after discarding the screen',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final service = _MockKeyService();
          final completion = Completer<SshKey?>();
          when(
            () => importing
                ? service.importKey(
                    name: 'Test key',
                    privateKeyPem: _privateKeyFixture,
                    passphrase: 'secret',
                  )
                : service.generateKey(
                    name: 'Test key',
                    keyType: SshKeyType.ed25519,
                    passphrase: 'secret',
                  ),
          ).thenAnswer((_) => completion.future);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                databaseProvider.overrideWithValue(db),
                keyServiceProvider.overrideWithValue(service),
              ],
              child: MaterialApp(
                home: Builder(
                  builder: (context) => Scaffold(
                    body: TextButton(
                      onPressed: () => Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (_) =>
                              KeyAddScreen(initialTabIndex: importing ? 1 : 0),
                        ),
                      ),
                      child: const Text('Add key'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Add key'));
          await tester.pumpAndSettle();
          for (final (label, value) in [
            ('Key Name', 'Test key'),
            if (importing) ('Private Key (PEM format)', _privateKeyFixture),
            (
              importing ? 'Passphrase (if encrypted)' : 'Passphrase (optional)',
              'secret',
            ),
          ]) {
            final field = find.widgetWithText(TextFormField, label);
            await tester.ensureVisible(field);
            await tester.enterText(field, value);
          }
          final submit = find.text(importing ? 'Import Key' : 'Generate Key');
          await tester.ensureVisible(submit);
          await tester.tap(submit);
          await tester.pump();
          expect(
            find.text(importing ? 'Importing...' : 'Generating...'),
            findsOneWidget,
          );

          await tester.tap(find.byType(BackButton));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.text('Discard'));
          await tester.pumpAndSettle();
          expect(find.byType(KeyAddScreen), findsNothing);
          completion.complete(
            SshKey(
              id: 1,
              name: 'Test key',
              keyType: 'ed25519',
              publicKey: 'public key',
              privateKey: _privateKeyFixture,
              createdAt: DateTime(2026),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    group('ssh_key_validation', () {
      test('key names validate the trimmed length', () {
        expect(validateSshKeyName(null), 'Please enter a name');
        expect(validateSshKeyName('   '), 'Please enter a name');
        expect(
          validateSshKeyName('x' * 256),
          'Name must be 255 characters or fewer',
        );
        expect(validateSshKeyName(' ${'x' * 255} '), isNull);
      });

      test('PEM validation only requires the existing envelope markers', () {
        expect(validateSshPrivateKeyPem(null), 'Please enter the private key');
        expect(validateSshPrivateKeyPem(''), 'Please enter the private key');
        for (final value in [
          ' ',
          '-----BEGIN TEST-----',
          '-----END TEST-----',
        ]) {
          expect(validateSshPrivateKeyPem(value), 'Invalid PEM format');
        }
        expect(validateSshPrivateKeyPem(_privateKeyFixture), isNull);
      });
    });
  });
}
