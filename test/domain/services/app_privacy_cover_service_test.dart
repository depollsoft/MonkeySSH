import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/app_privacy_cover_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

class _MutableAuthStateNotifier extends AuthStateNotifier {
  _MutableAuthStateNotifier(this._initial);

  final AuthState _initial;

  @override
  AuthState build() => _initial;

  AuthState get current => state;

  set current(AuthState value) {
    state = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('effectiveAppSwitcherPrivacyCoverProvider', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    test('defaults off without app lock and automatically enables when app lock turns on', () {
      final authNotifier = _MutableAuthStateNotifier(AuthState.notConfigured);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          authStateProvider.overrideWith(() => authNotifier),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isFalse);

      authNotifier.current = AuthState.unlocked;
      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isTrue);

      authNotifier.current = AuthState.locked;
      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isTrue);

      authNotifier.current = AuthState.notConfigured;
      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isFalse);
    });

    test('persists explicit override regardless of app lock state', () async {
      final authNotifier = _MutableAuthStateNotifier(AuthState.unlocked);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          authStateProvider.overrideWith(() => authNotifier),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isTrue);

      await container
          .read(appSwitcherPrivacyCoverNotifierProvider.notifier)
          .setEnabled(enabled: false);
      expect(container.read(effectiveAppSwitcherPrivacyCoverProvider), isFalse);

      // Reload from database into a fresh container while app lock is on.
      final settings = SettingsService(db);
      await settings.preload();
      final reloaded = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsServiceProvider.overrideWithValue(settings),
          authStateProvider.overrideWith(
            () => _MutableAuthStateNotifier(AuthState.unlocked),
          ),
        ],
      );
      addTearDown(reloaded.dispose);
      expect(reloaded.read(effectiveAppSwitcherPrivacyCoverProvider), isFalse);

      // Explicitly turning on while app lock is off also persists.
      await reloaded
          .read(appSwitcherPrivacyCoverNotifierProvider.notifier)
          .setEnabled(enabled: true);
      final settings2 = SettingsService(db);
      await settings2.preload();
      final reloadedNoAuth = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsServiceProvider.overrideWithValue(settings2),
          authStateProvider.overrideWith(
            () => _MutableAuthStateNotifier(AuthState.notConfigured),
          ),
        ],
      );
      addTearDown(reloadedNoAuth.dispose);
      expect(
        reloadedNoAuth.read(effectiveAppSwitcherPrivacyCoverProvider),
        isTrue,
      );
    });
  });

  group('AppPrivacyCoverService', () {
    const channel = MethodChannel('xyz.depollsoft.monkeyssh/app_privacy_test');

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('invokes native channel on iOS and Android and deduplicates repeated values', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final service = AppPrivacyCoverService(channel: channel);
      await service.setEnabled(enabled: true);
      await service.setEnabled(enabled: true);
      await service.setEnabled(enabled: false);

      expect(calls.map((c) => (c.method, c.arguments)), [
        ('setAppSwitcherCoverEnabled', true),
        ('setAppSwitcherCoverEnabled', false),
      ]);
    });

    test('skips native channel on desktop platforms', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return true;
          });

      for (final platform in const [
        TargetPlatform.macOS,
        TargetPlatform.windows,
        TargetPlatform.linux,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        final service = AppPrivacyCoverService(channel: channel);
        await service.setEnabled(enabled: true);
      }

      expect(calls, isEmpty);
    });

    test('ignores MissingPluginException gracefully', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final service = AppPrivacyCoverService(channel: channel);
      await expectLater(service.setEnabled(enabled: true), completes);
    });

    test('serializes in-flight disable followed by enable so native protection ends enabled', () async {
      final calls = <bool>[];
      final disableCompleter = Completer<bool>();
      final disableStarted = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) {
            final enabled = call.arguments as bool;
            calls.add(enabled);
            if (!enabled && !disableStarted.isCompleted) {
              disableStarted.complete();
              return disableCompleter.future;
            }
            return Future<bool>.value(true);
          });

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final service = AppPrivacyCoverService(channel: channel);
      await service.setEnabled(enabled: true);

      final disableFuture = service.setEnabled(enabled: false);
      await disableStarted.future;

      final reenableFuture = service.setEnabled(enabled: true);
      disableCompleter.complete(true);
      await Future.wait([disableFuture, reenableFuture]);

      expect(calls, [true, false, true]);
    });
  });
}
