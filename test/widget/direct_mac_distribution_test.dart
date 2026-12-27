import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/security/hardened_keychain_store.dart';
import 'package:monkeyssh/domain/models/app_distribution.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/desktop_update_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/nearby_sync_controller.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/upgrade_screen.dart';

class _Storage extends Mock implements FlutterSecureStorage {}

class _Store extends Mock implements InAppPurchase {}

void main() {
  const direct = bool.fromEnvironment('MONKEYSSH_DIRECT_MAC');
  void simulateMac() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  }

  test(
    'Mac keeps camera pairing, but only direct downloads update from GitHub',
    () {
      simulateMac();
      expect(isDirectMac, direct);
      expect(usesNearbyBilling, direct);
      expect(supportsNearbySync, isTrue);
      expect(supportsNearbyTextPairing, isFalse);
      expect(supportsDesktopUpdates, direct);
    },
  );

  if (!direct) return;

  test('direct app uses an independent login keychain service', () async {
    simulateMac();
    const options = MacOsOptions(
      accountName: 'xyz.depollsoft.monkeyssh.direct',
      usesDataProtectionKeychain: false,
    );
    final storage = _Storage();
    when(() => storage.read(key: 'test', mOptions: options))
        .thenAnswer((_) async => 'value');
    when(() => storage.write(key: 'test', value: 'value', mOptions: options))
        .thenAnswer((_) async {});
    final store = HardenedKeychainStore(storage);
    expect(await store.read('test'), 'value');
    await store.write('test', 'value');
    verify(() => storage.read(key: 'test', mOptions: options)).called(1);
    verify(() => storage.write(key: 'test', value: 'value', mOptions: options))
        .called(1);
    verifyNoMoreInteractions(storage);
  });

  test(
    'direct app never migrates a database from unsandboxed Documents',
    () async {
      simulateMac();
      final dir = await Directory.systemTemp.createTemp('direct-mac-test');
      addTearDown(() => dir.delete(recursive: true));
      final file = await resolveDatabaseFile(
        getSupportDirectory: () async => dir,
        getDocumentsDirectory: () async =>
            fail('Read the user Documents folder'),
        applyFilePolicy: (directory, database) async =>
            expect(directory.path, dir.path),
      );
      expect(file.parent.path, dir.path);
    },
  );

  testWidgets(
    'direct Mac offers pairing, ignores cached purchases, and accepts shared Pro',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      await settings.setBool(SettingKeys.monetizationProUnlocked, value: true);
      await settings.setString(
        SettingKeys.monetizationActiveProductId,
        MonetizationProductIds.iosProLifetimeProd,
      );
      final store = _Store();
      final service = MonetizationService(
        settings,
        inAppPurchase: store,
        allowDebugUnlock: false,
      );
      addTearDown(service.dispose);
      await service.initialize();
      await service.refreshStoreEntitlement();
      expect(
        service.currentState.billingAvailability,
        MonetizationBillingAvailability.unsupported,
      );
      expect(service.currentState.isProUnlocked, isFalse);
      expect((await service.restorePurchases()).success, isFalse);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [monetizationServiceProvider.overrideWithValue(service)],
          child: const MaterialApp(home: UpgradeScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Pro on Mac'), findsOneWidget);
      expect(find.text('Open Nearby sync'), findsOneWidget);
      expect(find.text('Terms of Use (EULA)'), findsNothing);
      service.setNearbyProUntil(DateTime.now().add(const Duration(days: 1)));
      await tester.pumpAndSettle();
      expect(find.textContaining('Pro is shared'), findsOneWidget);
      expect(service.currentState.storeVerifiedAt, isNull);
      verifyZeroInteractions(store);
      service.setNearbyProUntil(null);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
