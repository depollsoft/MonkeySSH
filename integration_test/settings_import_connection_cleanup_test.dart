// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/background_ssh_service.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/home_screen.dart';
import 'package:monkeyssh/presentation/screens/settings_screen.dart';

import '../test/helpers/fake_ssh_service.dart';
import '../test/support/settings_import_test_helpers.dart';

const _backgroundSshChannel = MethodChannel(
  'xyz.depollsoft.monkeyssh/ssh_service',
);

Widget _buildScreen({
  required ProviderContainer container,
  required Widget child,
}) => UncontrolledProviderScope(
  container: container,
  child: MaterialApp(home: child),
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'replace import clears stale connections before returning to HomeScreen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 2000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      BackgroundSshService.debugIsSupportedPlatformOverride = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_backgroundSshChannel, (_) async => null);
      addTearDown(() async {
        BackgroundSshService.debugIsSupportedPlatformOverride = null;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_backgroundSshChannel, null);
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepository = HostRepository(db, encryptionService);
      final keyRepository = KeyRepository(db, encryptionService);
      final originalHostId = await hostRepository.insert(
        HostsCompanion.insert(
          label: 'Current Host',
          hostname: 'current.example.com',
          username: 'tester',
        ),
      );

      final encodedPayload = await createImportedHostMigrationPayload();

      setFakeFilePickerResult(
        result: [
          AppPlatformFile(
            name: 'migration.monkeysshx',
            size: encodedPayload.length,
            bytes: Uint8List.fromList(utf8.encode(encodedPayload)),
          ),
        ],
      );

      final fakeSshService = FakeSshService();
      final transferService = SecureTransferService(
        db,
        keyRepository,
        hostRepository,
      );
      final container = ProviderContainer(
        overrides: [
          ...settingsImportOverrides(db, transferService),
          secretEncryptionServiceProvider.overrideWithValue(encryptionService),
          sshServiceProvider.overrideWithValue(fakeSshService),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _buildScreen(container: container, child: const HomeScreen()),
      );
      await tester.pumpAndSettle();

      final connectResult = await container
          .read(activeSessionsProvider.notifier)
          .connect(originalHostId, forceNew: true);
      expect(connectResult.success, isTrue);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Connections'));
      await tester.pumpAndSettle();
      expect(find.text('Current Host'), findsOneWidget);

      await tester.pumpWidget(
        _buildScreen(container: container, child: const SettingsScreen()),
      );
      await tester.pumpAndSettle();

      await replaceByMigrationImport(tester);

      await tester.pumpWidget(
        _buildScreen(container: container, child: const HomeScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('Imported Host'), findsOneWidget);

      await tester.tap(find.text('Connections'));
      await tester.pumpAndSettle();

      expect(find.text('No active connections'), findsOneWidget);
      expect(find.text('Host $originalHostId'), findsNothing);
    },
  );
}
