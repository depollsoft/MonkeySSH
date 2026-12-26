import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

// ignore_for_file: public_member_api_docs

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:local_auth/local_auth.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/app_metadata.dart';
import 'package:monkeyssh/app/routes.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/nearby_sync_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart'
    show AgentLaunchPreset;
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/background_ssh_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/nearby_group.dart';
import 'package:monkeyssh/domain/services/nearby_network.dart';
import 'package:monkeyssh/domain/services/nearby_sync_controller.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/settings/initial_sync_dialog.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_components.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_search.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_selection.dart';
import 'package:monkeyssh/presentation/screens/settings_screen.dart';
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../support/settings_import_test_helpers.dart';

class _RecordingUrlLauncher extends UrlLauncherPlatform {
  final launchedUrls = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launchedUrls.add(url);
    return true;
  }
}

const _backgroundSshChannel = MethodChannel(
  'xyz.depollsoft.monkeyssh/ssh_service',
);

class _SupportedButUnavailableAuthService extends FakeAuthService {
  @override
  Future<BiometricAvailability> getBiometricAvailability() async =>
      const BiometricAvailability(
        isDeviceAuthSupported: true,
        isBiometricHardwareSupported: true,
        enrolledBiometrics: [],
      );
}

class _ToggleableBiometricAuthService extends FakeAuthService {
  bool biometricEnabled = false;

  @override
  Future<bool> isAuthEnabled() async => true;

  @override
  Future<bool> isDeviceAuthSupported() async => true;

  @override
  Future<bool> isBiometricHardwareSupported() async => true;

  @override
  Future<bool> isBiometricAvailable() async => true;

  @override
  Future<bool> isBiometricEnabled() async => biometricEnabled;

  @override
  Future<BiometricAvailability> getBiometricAvailability() async =>
      const BiometricAvailability(
        isDeviceAuthSupported: true,
        isBiometricHardwareSupported: true,
        enrolledBiometrics: [BiometricType.fingerprint],
      );

  @override
  Future<void> setBiometricEnabled({required bool enabled}) async {
    biometricEnabled = enabled;
  }
}

class _UnlockedAuthStateNotifier extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;
}

class _UnknownAuthStateNotifier extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unknown;
}

class _ChangePinAuthService extends FakeAuthService {
  bool shouldSucceed = false;
  int changePinCallCount = 0;

  @override
  Future<bool> changePin(String currentPin, String newPin) async {
    changePinCallCount += 1;
    return shouldSucceed;
  }
}

class _ThrowingChangePinAuthService extends FakeAuthService {
  @override
  Future<bool> changePin(String currentPin, String newPin) async {
    throw Exception('storage unavailable');
  }
}

class _MockMonetizationService extends Mock implements MonetizationService {}

class _NearbyNetwork extends Mock implements NearbyNetwork {}

class _MockSecureTransferService extends Mock
    implements SecureTransferService {}

class _FixedAuthStateNotifier extends AuthStateNotifier {
  _FixedAuthStateNotifier(this._value);

  final AuthState _value;

  @override
  AuthState build() => _value;
}

MonetizationService _paidBilling() {
  final billing = _MockMonetizationService();
  when(() => billing.currentState).thenReturn(
    MonetizationState.initial(debugUnlockAvailable: false)
        .copyWith(entitlements: const MonetizationEntitlements.pro()),
  );
  return billing;
}

Future<void> _pumpSettingsScreen(
  WidgetTester tester, {
  required AppDatabase db,
  bool? pro,
  SecureTransferService? transferService,
  NearbySyncController? nearby,
  AuthState? authState,
  bool settle = true,
  Size viewport = const Size(390, 844),
  SettingsCategory? initialCategory,
}) async {
  tester.view.physicalSize = viewport;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final access = MonetizationState.initial(debugUnlockAvailable: false)
      .copyWith(
        entitlements: pro ?? false
            ? const MonetizationEntitlements.pro()
            : const MonetizationEntitlements.free(),
      );
  final billing = _MockMonetizationService();
  when(() => billing.currentState).thenReturn(access);
  when(billing.refreshCatalog).thenAnswer((_) async {});
  when(() => billing.canUseFeature(MonetizationFeature.agentManagement))
      .thenAnswer((_) async => pro ?? false);
  when(() => billing.canUseFeature(MonetizationFeature.migrationImportExport))
      .thenAnswer((_) async => pro ?? false);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        if (nearby != null) nearbySyncProvider.overrideWithValue(nearby),
        if (transferService != null)
          secureTransferServiceProvider.overrideWithValue(transferService),
        if (pro != null) ...[
          monetizationServiceProvider.overrideWithValue(billing),
          monetizationStateProvider.overrideWith((ref) => Stream.value(access)),
        ],
        authServiceProvider.overrideWithValue(FakeAuthService()),
        authStateProvider.overrideWith(
          authState == null
              ? MockAuthStateNotifier.new
              : () => _FixedAuthStateNotifier(authState),
        ),
      ],
      child: MaterialApp(
        home: SettingsScreen(initialCategory: initialCategory),
      ),
    ),
  );

  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

Future<void> _openCategory(
  WidgetTester tester,
  SettingsCategory category, {
  bool settle = true,
}) async {
  final tile = find.byKey(category.hubKey);
  await tester.scrollUntilVisible(
    tile,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
  await tester.tap(tile);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }
}

void main() {
  group('SettingsScreen', () {
    setUp(() {
      PackageInfo.setMockInitialValues(
        appName: 'MonkeySSH',
        packageName: 'xyz.depollsoft.monkeyssh',
        version: '0.1.1',
        buildNumber: '123',
        buildSignature: '',
      );
      BackgroundSshService.debugIsAndroidPlatformOverride = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            _backgroundSshChannel,
            (call) async => switch (call.method) {
              'isBatteryOptimizationIgnored' => false,
              'requestDisableBatteryOptimization' => true,
              _ => null,
            },
          );
    });

    tearDown(() {
      BackgroundSshService.debugIsAndroidPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_backgroundSshChannel, null);
    });

    testWidgets('displays hub groups and all core categories cleanly', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);

      expect(find.text('Settings'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-search-field')),
        findsOneWidget,
      );
      expect(find.text('MonkeySSH Pro'), findsOneWidget);
      expect(find.text('workspace'), findsOneWidget);
      expect(find.text('security & data'), findsOneWidget);
      expect(find.text('system'), findsOneWidget);

      expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.terminal.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.agents.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.notifications.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.security.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.transfer.hubKey), findsOneWidget);
      expect(find.byKey(SettingsCategory.about.hubKey), findsOneWidget);
    });

    testWidgets('search filters settings across categories and navigates', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);

      await tester.enterText(
        find.byKey(const ValueKey('settings-search-field')),
        'osc',
      );
      await tester.pumpAndSettle();

      expect(find.text('3 results'), findsOneWidget);
      expect(find.text('Remote can update clipboard'), findsOneWidget);
      expect(find.text('Remote can read clipboard'), findsOneWidget);
      expect(find.text('Desktop notifications'), findsOneWidget);

      await tester.tap(find.text('Desktop notifications'));
      await tester.pumpAndSettle();

      expect(find.text('in-session alerts'), findsOneWidget);
      expect(find.text('Bell sound'), findsOneWidget);
    });

    for (final width in [390.0, 900.0]) {
      testWidgets(
        'preset search focuses the host group without changing a choice at $width',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          await db
              .into(db.hosts)
              .insert(
                HostsCompanion.insert(
                  label: 'Build box',
                  hostname: 'build.example',
                  username: 'dev',
                  pushWhenClosed: const Value(false),
                ),
              );
          await _pumpSettingsScreen(tester, db: db, viewport: Size(width, 510));
          await tester.enterText(
            find.byKey(const ValueKey('settings-search-field')),
            'unmute',
          );
          await tester.pumpAndSettle();
          await tester.tap(
            find.text('Notification presets and temporary mute'),
          );
          await tester.pumpAndSettle();
          final target = find.byKey(const ValueKey(SettingsControl.hostAlerts));
          expect(target, findsOneWidget);
          expect(
            Focus.of(tester.element(find.text('alerts by host'))).hasFocus,
            isTrue,
          );
          expect(find.text('Build box').hitTestable(), findsOneWidget);
          expect(find.text('Mute this host'), findsNothing);
          await tester.tap(find.text('Build box'));
          await tester.pumpAndSettle();
          expect(find.text('Mute this host'), findsOneWidget);
          final host = await db.select(db.hosts).getSingle();
          expect(host.notificationsMutedUntilMs, isNull);
          expect(host.pushWhenClosed, isFalse);
        },
      );

      testWidgets(
        'a search reveals the matching row and preserves results at $width',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          await _pumpSettingsScreen(tester, db: db, viewport: Size(width, 620));
          final search = find.byKey(const ValueKey('settings-search-field'));
          await tester.enterText(search, 'clipboard');
          await tester.pumpAndSettle();
          final result = find.text('Remote can read clipboard');
          await tester.tap(result);
          await tester.pumpAndSettle();
          expect(result.hitTestable(), findsOneWidget);
          expect(
            find.ancestor(of: result, matching: find.byType(SwitchListTile)),
            findsOneWidget,
          );
          if (width < 720) {
            await tester.binding.handlePopRoute();
          } else {
            await tester.tap(find.text('Search results'));
          }
          await tester.pumpAndSettle();
          expect(
            tester.widget<TextField>(search).controller!.text,
            'clipboard',
          );
          expect(find.text('Remote can update clipboard'), findsOneWidget);
          expect(result, findsOneWidget);
        },
      );
    }

    testWidgets('search shows empty state and clears cleanly', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);

      await tester.enterText(
        find.byKey(const ValueKey('settings-search-field')),
        'zzzz-nonexistent',
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('no matching settings'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('settings-search-clear')));
      await tester.pumpAndSettle();

      expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
    });

    testWidgets('uses master-detail layout on wide screens', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db, viewport: const Size(960, 720));

      expect(
        find.byKey(const ValueKey('settings-appearance-preview')),
        findsOneWidget,
      );
      expect(find.byKey(SettingsCategory.agents.hubKey), findsOneWidget);

      await tester.tap(find.byKey(SettingsCategory.agents.hubKey));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('settings-agent-window-mode')),
        findsOneWidget,
      );
      expect(find.text('Custom agents'), findsOneWidget);
      expect(find.text('MCP servers'), findsOneWidget);
    });

    testWidgets('wide rail exposes button and selected semantics', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db, viewport: const Size(960, 720));

      expect(
        tester.getSemantics(find.byKey(SettingsCategory.appearance.hubKey)),
        isSemantics(isButton: true, isSelected: true),
      );
      expect(
        tester.getSemantics(find.byKey(SettingsCategory.agents.hubKey)),
        isSemantics(isButton: true, isSelected: false),
      );

      await tester.tap(find.byKey(SettingsCategory.agents.hubKey));
      await tester.pumpAndSettle();

      expect(
        tester.getSemantics(find.byKey(SettingsCategory.appearance.hubKey)),
        isSemantics(isButton: true, isSelected: false),
      );
      expect(
        tester.getSemantics(find.byKey(SettingsCategory.agents.hubKey)),
        isSemantics(isButton: true, isSelected: true),
      );
      semantics.dispose();
    });

    testWidgets(
      'adapts an open narrow category into master-detail when widened',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.agents);
        expect(find.byKey(SettingsCategory.appearance.hubKey), findsNothing);
        expect(
          find.byKey(const ValueKey('settings-agent-window-mode')),
          findsOneWidget,
        );

        // Widen to desktop/tablet: rail appears and Agents stays selected.
        tester.view.physicalSize = const Size(960, 720);
        await tester.pumpAndSettle();

        expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings-agent-window-mode')),
          findsOneWidget,
        );
        expect(find.textContaining('agents'), findsWidgets);

        // Select a different category in two-pane mode, then narrow again:
        // the newly selected category should remain open rather than resetting.
        await tester.tap(find.byKey(SettingsCategory.terminal.hubKey));
        await tester.pumpAndSettle();
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpAndSettle();
        expect(find.text('Keep screen awake'), findsOneWidget);

        // Tap Back to return from the category page to the hub.
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
      },
    );

    testWidgets('selecting a search result unfocuses the search field', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.displayFeatures = const [
        DisplayFeature(
          bounds: Rect.fromLTRB(0, 455.5, 669, 495.5),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ];
      addTearDown(tester.view.resetDisplayFeatures);

      await _pumpSettingsScreen(tester, db: db, viewport: const Size(669, 951));

      final searchField = find.byKey(const ValueKey('settings-search-field'));
      await tester.tap(searchField);
      await tester.enterText(searchField, 'osc');
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, isNotNull);

      await tester.tap(find.text('Desktop notifications'));
      await tester.pumpAndSettle();

      final fieldFocusNode = tester.widget<TextField>(searchField).focusNode!;
      expect(fieldFocusNode.hasFocus, isFalse);
      expect(find.text('Bell sound'), findsOneWidget);
    });

    testWidgets(
      'appearance dialogs still commit after resizing across 720 px',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.appearance);
        await tester.scrollUntilVisible(
          find.text('Font size'),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Font size'));
        await tester.pumpAndSettle();

        // Resize across the wide breakpoint while the dialog is open.
        tester.view.physicalSize = const Size(960, 720);
        await tester.pumpAndSettle();

        await tester.tap(find.widgetWithText(FilledButton, 'Apply'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byType(AlertDialog), findsNothing);
      },
    );

    testWidgets(
      'standalone agent screens survive widening past 720 px without disposal',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);

        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.agents);
        await tester.tap(find.text('Custom agents'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Custom Agents'), findsOneWidget);

        // Widen past 720 px while Custom Agents is open on top.
        tester.view.physicalSize = const Size(960, 720);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('Custom Agents'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(Duration.zero);
      },
    );

    testWidgets(
      'system Back dismisses a covering dialog before popping narrow category',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) => const SettingsScreen(),
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              authServiceProvider.overrideWithValue(FakeAuthService()),
              authStateProvider.overrideWith(MockAuthStateNotifier.new),
            ],
            child: MaterialApp.router(routerConfig: router),
          ),
        );
        await tester.pumpAndSettle();

        await _openCategory(tester, SettingsCategory.appearance);
        await tester.scrollUntilVisible(
          find.text('Font size'),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Font size'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);

        // Simulate Android system Back: should dismiss the dialog, keeping
        // Appearance open rather than popping the hidden category underneath.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(find.byType(AlertDialog), findsNothing);
        expect(find.text('Font size'), findsOneWidget);
        expect(find.byKey(SettingsCategory.appearance.hubKey), findsNothing);

        // A second system Back pops Appearance back to the Settings hub.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
      },
    );

    testWidgets(
      'predictive back gesture returns to hub instead of dismissing Settings',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final router = GoRouter(
          initialLocation: '/settings',
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) =>
                  const Scaffold(body: Text('Home destination')),
              routes: [
                GoRoute(
                  path: 'settings',
                  builder: (context, state) => const SettingsScreen(),
                ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              authServiceProvider.overrideWithValue(FakeAuthService()),
              authStateProvider.overrideWith(MockAuthStateNotifier.new),
            ],
            child: MaterialApp.router(
              theme: FluttyTheme.dark,
              routerConfig: router,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _openCategory(tester, SettingsCategory.appearance);
        expect(find.byKey(SettingsCategory.appearance.hubKey), findsNothing);

        // Start and commit an Android predictive back gesture via the platform
        // backGesture channel.
        Future<Object?> sendBackGesture(String method, [Object? args]) async {
          final completer = Completer<Object?>();
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            SystemChannels.backGesture.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, args),
            ),
            (data) {
              completer.complete(
                data == null
                    ? null
                    : const StandardMethodCodec().decodeEnvelope(data),
              );
            },
          );
          return completer.future;
        }

        final handled = await sendBackGesture(
          'startBackGesture',
          <String, Object?>{
            'touchOffset': <double>[10, 300],
            'progress': 0.0,
            'swipeEdge': 0,
          },
        );
        expect(handled, isTrue);
        await sendBackGesture('updateBackGestureProgress', <String, Object?>{
          'touchOffset': <double>[140, 300],
          'progress': 0.5,
          'swipeEdge': 0,
        });
        await tester.pump();
        await sendBackGesture('commitBackGesture');
        await tester.pumpAndSettle();

        // Returns to Settings hub rather than popping all the way to Home.
        expect(find.byKey(SettingsCategory.appearance.hubKey), findsOneWidget);
        expect(find.text('Home destination'), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'system Back dismisses nested modal sheets in two-pane layout',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.view.physicalSize = const Size(960, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final router = GoRouter(
          initialLocation: '/settings',
          routes: [
            GoRoute(
              path: '/',
              builder: (context, state) =>
                  const Scaffold(body: Text('Home destination')),
              routes: [
                GoRoute(
                  path: 'settings',
                  builder: (context, state) => const SettingsScreen(
                    initialCategory: SettingsCategory.terminal,
                  ),
                ),
              ],
            ),
          ],
        );
        addTearDown(router.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              authServiceProvider.overrideWithValue(FakeAuthService()),
              authStateProvider.overrideWith(MockAuthStateNotifier.new),
            ],
            child: MaterialApp.router(
              theme: FluttyTheme.dark,
              routerConfig: router,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final shortcutsTile = find.byKey(
          const ValueKey('settings-keyboard-shortcuts'),
        );
        await tester.scrollUntilVisible(
          shortcutsTile,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        await tester.tap(shortcutsTile);
        await tester.pumpAndSettle();
        expect(find.text('keyboard shortcuts'), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        expect(find.text('keyboard shortcuts'), findsNothing);
        expect(find.byKey(SettingsCategory.terminal.hubKey), findsOneWidget);
        expect(find.text('Home destination'), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('splits hub and detail across a vertical display fold', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.displayFeatures = const [
        DisplayFeature(
          bounds: Rect.fromLTRB(455.5, 0, 495.5, 669),
          type: DisplayFeatureType.fold,
          state: DisplayFeatureState.postureHalfOpened,
        ),
      ];
      addTearDown(tester.view.resetDisplayFeatures);

      await _pumpSettingsScreen(
        tester,
        db: db,
        viewport: const Size(951, 669),
        initialCategory: SettingsCategory.agents,
      );

      final hubRect = tester.getRect(
        find.byKey(SettingsCategory.agents.hubKey),
      );
      final detailRect = tester.getRect(
        find.byKey(const ValueKey('settings-agent-window-mode')),
      );
      expect(hubRect.right, lessThanOrEqualTo(455.5));
      expect(detailRect.left, greaterThanOrEqualTo(495.5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('live appearance preview uses configured 8–32 pt font sizes', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(tester, db: db);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsScreen)),
      );
      await container.read(fontSizeNotifierProvider.notifier).setFontSize(32);
      await _openCategory(tester, SettingsCategory.appearance);

      final previewCard = find.byKey(
        const ValueKey('settings-appearance-preview'),
      );
      final sampleText = tester
          .widgetList<Text>(
            find.descendant(of: previewCard, matching: find.byType(Text)),
          )
          .firstWhere((text) => text.textSpan != null);
      expect(sampleText.textSpan!.style!.fontSize, 32);
      expect(tester.takeException(), isNull);
    });

    testWidgets('search empty state, About wordmark, and detail heading avoid overflow '
        'under large accessibility text scaling', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      // 1) Search empty state at 390 px, 200% text scaling.
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(390, 844),
                textScaler: TextScaler.linear(2),
              ),
              child: SettingsScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('settings-search-field')),
        'zzz',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('no matching settings'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2) Appearance Theme row and About wordmark at 320 px, 300% scaling.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.physicalSize = const Size(320, 844);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(320, 844),
                textScaler: TextScaler.linear(3),
              ),
              child: SettingsScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.appearance);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.about);
      expect(tester.takeException(), isNull);

      // 3) Wide detail heading ("security & privacy") at 720 px, 200% scaling.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.physicalSize = const Size(720, 844);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(720, 844),
                textScaler: TextScaler.linear(2),
              ),
              child: SettingsScreen(initialCategory: SettingsCategory.security),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('security & privacy'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    for (final viewport in [const Size(390, 844), const Size(951, 669)]) {
      testWidgets(
        'terminal settings align icons and labels at ${viewport.width}',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          await _pumpSettingsScreen(tester, db: db, viewport: viewport);
          await _openCategory(tester, SettingsCategory.terminal);

          double iconCenter(String title) {
            final tile = find.widgetWithText(ListTile, title);
            final icon = tester.widget<ListTile>(tile).leading!;
            return tester
                .getCenter(
                  find.descendant(of: tile, matching: find.byWidget(icon)),
                )
                .dx;
          }

          for (final (first, second) in [
            ('Clickable file paths', 'Path link underlines'),
            ('Remote can update clipboard', 'Remote can read clipboard'),
            ('Tap to show keyboard', 'Keyboard shortcuts'),
          ]) {
            await tester.scrollUntilVisible(
              find.text(second),
              200,
              scrollable: find.byType(Scrollable).last,
            );
            await tester.pumpAndSettle();

            expect(iconCenter(second), iconCenter(first), reason: second);
            expect(
              tester.getTopLeft(find.text(second)).dx,
              tester.getTopLeft(find.text(first)).dx,
              reason: second,
            );
          }
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }

    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      testWidgets('explains platform-specific local clipboard reads', (
        tester,
      ) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.terminal);
        await tester.scrollUntilVisible(
          find.text('Remote can read clipboard'),
          300,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            platform == TargetPlatform.iOS
                ? 'Allow remote OSC 52 queries to read local clipboard text. '
                      'The clipboard is not polled automatically on iOS.'
                : 'Allow remote OSC 52 queries and clipboard sync to send local clipboard text to the connected host',
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }, variant: TargetPlatformVariant.only(platform));
    }

    testWidgets(
      'free users must upgrade before enabling agent update indicators',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db, pro: false);
        await _openCategory(tester, SettingsCategory.agents);
        final tile = find.byKey(
          const ValueKey('settings-agent-update-notifications'),
        );
        expect(tester.widget<SwitchListTile>(tile).value, isFalse);
        await tester.tap(tile);
        await tester.pumpAndSettle();
        expect(find.text('Manage remote coding agents'), findsOneWidget);
        expect(
          await SettingsService(
            db,
          ).getBool(SettingKeys.agentUpdateNotifications, defaultValue: true),
          isTrue,
        );
      },
    );

    testWidgets('a desktop offers and persists Enter sends message', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db, pro: true);
      await _openCategory(tester, SettingsCategory.agents);
      final tile = find.descendant(
        of: find.byKey(const ValueKey('settings-chat-enter-sends')),
        matching: find.byType(SwitchListTile),
      );

      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
      expect(
        await SettingsService(db).getBool(SettingKeys.chatEnterSends),
        isTrue,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('a phone does not offer Enter sends message', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db, pro: true);
      await _openCategory(tester, SettingsCategory.agents);

      expect(find.text('Enter sends message'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('shows and persists the agent update indicator toggle', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db, pro: true);
      await _openCategory(tester, SettingsCategory.agents);
      final tile = find.byKey(
        const ValueKey('settings-agent-update-notifications'),
      );

      expect(find.text('Agent update indicators'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(tile).value, isTrue);
      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
      expect(
        await SettingsService(db)
            .getBool(SettingKeys.agentUpdateNotifications, defaultValue: true),
        isFalse,
      );
    });

    testWidgets('sets the app-wide agent window mode', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.agents);
      final tile = find.byKey(const ValueKey('settings-agent-window-mode'));

      expect(find.textContaining('Ask every time'), findsOneWidget);
      expect(
        find.textContaining(
          'Choose Terminal or Native chat for each new agent window.',
        ),
        findsOneWidget,
      );

      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'Choose the default for agents that support both experiences.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Open the focused chat, tools, and permissions interface.'),
        findsOneWidget,
      );
      expect(find.text('Open the agent’s full terminal CLI.'), findsOneWidget);
      await tester.tap(find.text('Prefer native chat').last);
      await tester.pumpAndSettle();

      expect(find.textContaining('Prefer native chat'), findsOneWidget);
      expect(
        await SettingsService(db)
            .getString(SettingKeys.agentWindowModePreference),
        'native',
      );
    });

    testWidgets('toggles shell completion popups from terminal settings', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.terminal);

      final tile = find.widgetWithText(
        SwitchListTile,
        'Shell completion popups',
      );
      expect(tile, findsOneWidget);

      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(
        await SettingsService(db)
            .getBool(SettingKeys.shellCompletions, defaultValue: true),
        isFalse,
      );
    });

    testWidgets(
      'Reconnect open hosts is searchable and toggles from terminal settings',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final entry = buildSettingsSearchIndex(
          pushAvailable: false,
        ).singleWhere((candidate) => candidate.matches('reconnect open hosts'));
        expect(entry.category, SettingsCategory.terminal);
        expect(entry.target, SettingsControl.autoReconnectOpenHosts);

        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, entry.category);

        final tile = find.widgetWithText(SwitchListTile, entry.title);
        expect(tile, findsOneWidget);
        expect(tester.widget<SwitchListTile>(tile).value, isTrue);

        await tester.tap(tile);
        await tester.pumpAndSettle();

        expect(
          await SettingsService(db)
              .getBool(SettingKeys.autoReconnectOpenHosts, defaultValue: true),
          isFalse,
        );
      },
    );

    testWidgets('HTML preview is searchable and can be enabled and disabled', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      final entry = buildSettingsSearchIndex(pushAvailable: false)
          .singleWhere((entry) => entry.matches('sftp html preview'));
      expect(entry.category, SettingsCategory.terminal);
      await _pumpSettingsScreen(tester, db: db, pro: false);
      await _openCategory(tester, entry.category);
      final tile = find.widgetWithText(SwitchListTile, entry.title);
      await tester.scrollUntilVisible(
        tile,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(tile).value, isFalse);
      for (final enabled in [true, false]) {
        await tester.tap(tile);
        await tester.pumpAndSettle();
        expect(tester.widget<SwitchListTile>(tile).value, enabled);
        expect(
          await settings.getBool(SettingKeys.sftpPreviewHtmlByDefault),
          enabled,
        );
      }
    });

    testWidgets('HTML preview setting is hidden without a WebView', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      expect(
        buildSettingsSearchIndex(pushAvailable: false)
            .where((entry) => entry.matches('sftp html preview')),
        isEmpty,
      );
      await _pumpSettingsScreen(tester, db: db, pro: false);
      await _openCategory(tester, SettingsCategory.terminal);
      await tester.scrollUntilVisible(
        find.text('Open forwarded links in app'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(find.text('Path link underlines'), findsOneWidget);
      expect(find.text('Preview HTML by default'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('toggles forwarded link browser from terminal settings', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.terminal);

      await tester.scrollUntilVisible(
        find.text('Open forwarded links in app'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      final tile = find.widgetWithText(
        SwitchListTile,
        'Open forwarded links in app',
      );
      expect(tile, findsOneWidget);

      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(
        await SettingsService(db)
            .getBool(SettingKeys.portForwardBrowserLinks, defaultValue: true),
        isFalse,
      );
    });

    testWidgets(
      'shell alerts explain the desktop exception without changing the host',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Shell box',
                hostname: 'dev.example',
                username: 'dev',
              ),
            );
        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.notifications);
        expect(find.text('Shell notifications'), findsOneWidget);
        await tester.tap(find.text('Desktop notifications'));
        await tester.pumpAndSettle();
        expect(find.text('Desktop notifications off'), findsOneWidget);
        expect(
          (await db.select(db.hosts).getSingle()).notifyShellNotifications,
          isTrue,
        );
        await tester.tap(find.text('Desktop notifications'));
        await tester.pumpAndSettle();
        expect(find.text('Shell notifications'), findsOneWidget);
      },
    );

    testWidgets('plain shell and tmux hosts show only applicable alerts', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      for (final tmux in [false, true]) {
        await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: tmux ? 'Tmux box' : 'Shell box',
                hostname: 'dev.example',
                username: 'dev',
                remoteMuxBackend: Value(tmux ? 'tmux' : null),
                tmuxSessionName: Value(tmux ? 'main' : null),
                notifyWindowAlerts: const Value(false),
                notifyShellNotifications: const Value(false),
              ),
            );
      }
      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.notifications);
      expect(find.text('Off'), findsNWidgets(2));
      expect(find.text('All completions'), findsNothing);
      for (final label in ['Shell box', 'Tmux box']) {
        final host = find.text(label);
        await tester.ensureVisible(host);
        await tester.tap(host);
        await tester.pumpAndSettle();
        expect(find.text('Only when you need me'), findsNothing);
        expect(find.text('Mute this host'), findsOneWidget);
        expect(find.text('Shell notifications'), findsNothing);
        await tester.tap(find.text('Customize'));
        await tester.pumpAndSettle();
        expect(
          find.text('Window alerts'),
          label == 'Tmux box' ? findsOneWidget : findsNothing,
        );
        expect(find.text('Shell notifications'), findsOneWidget);
        await tester.ensureVisible(host);
        await tester.tap(host);
        await tester.pumpAndSettle();
      }
    });

    testWidgets(
      'OpenClaw uses its configured workspace without session discovery',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final id = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Dev box',
                hostname: 'dev.example',
                username: 'demo',
              ),
            );
        await AgentLaunchPresetService(SettingsService(db)).setPresetForHost(
          id,
          const AgentLaunchPreset(
            tool: AgentLaunchTool.openclaw,
            tmuxSessionName: 'work',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          ),
        );
        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.notifications);
        await tester.tap(find.text('Dev box'));
        await tester.pumpAndSettle();
        expect(find.text('Only when you need me'), findsOneWidget);
        await tester.ensureVisible(find.text('Customize'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Customize').hitTestable());
        await tester.pumpAndSettle();
        expect(find.text('Window alerts'), findsOneWidget);
      },
    );

    testWidgets('host presets and mute work without enabling push', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Dev box',
              hostname: 'dev.example',
              username: 'dev',
              remoteMuxBackend: const Value('monkeyMux'),
              tmuxSessionName: const Value('main'),
              notifyWindowAlerts: const Value(false),
              pushWhenClosed: const Value(false),
            ),
          );
      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.notifications);
      expect(find.text('Custom'), findsOneWidget);
      Future<void> choose(String label) async {
        final item = find.text(label).last;
        await tester.ensureVisible(item);
        await tester.pumpAndSettle();
        await tester.tap(item);
        await tester.pumpAndSettle();
      }

      await choose('Dev box');
      expect(find.text('Agent finished'), findsNothing);
      expect(find.text('All completions'), findsOneWidget);
      // A preset replaces all the switches even after a concurrent edit.
      await db
          .update(db.hosts)
          .write(const HostsCompanion(notifyAgentAttention: Value(false)));
      await tester.pumpAndSettle();
      await choose('Only when you need me');
      Future<Host> saved() => db.select(db.hosts).getSingle();
      final attention = await saved();
      expect(attention.notifyAgentAttention, isTrue);
      expect(attention.notifyAgentFinished, isFalse);
      expect(attention.notifyWindowAlerts, isFalse);
      expect(attention.notifyShellNotifications, isFalse);
      expect(attention.pushWhenClosed, isFalse);

      await choose('Mute this host');
      expect(find.text('Mute Dev box?'), findsOneWidget);
      expect(
        find.text(
          'Includes approvals. Pending requests can alert you when mute ends.',
        ),
        findsOneWidget,
      );
      await choose('1 hour');
      final deadline = (await saved()).notificationsMutedUntilMs;
      expect(deadline, greaterThan(DateTime.now().millisecondsSinceEpoch));
      expect(find.textContaining('Muted until'), findsOneWidget);
      expect(find.text('Unmute'), findsOneWidget);
      expect(find.textContaining('Reconnect'), findsNothing);
      // Undo only the preset, leaving the later mute and push opt-out intact.
      await choose('Undo');
      expect((await saved()).notifyAgentAttention, isFalse);
      expect((await saved()).notificationsMutedUntilMs, deadline);
      await choose('All completions');
      expect((await saved()).notificationsMutedUntilMs, deadline);
      await choose('Customize');
      await choose('Window alerts');
      // A stale Undo cannot overwrite a newer customization.
      expect(find.text('Undo'), findsNothing);
      expect((await saved()).notifyWindowAlerts, isTrue);
      await choose('Unmute');
      final restored = await saved();
      expect(restored.notificationsMutedUntilMs, isNull);
      expect(restored.notifyAgentAttention, isTrue);
      expect(restored.notifyAgentFinished, isTrue);
      expect(restored.notifyWindowAlerts, isTrue);
      expect(restored.notifyShellNotifications, isFalse);
      expect(restored.pushWhenClosed, isFalse);
      expect(find.text('Custom'), findsOneWidget);
      await choose('Off');
      await choose('All activity');
      await choose('Off');
      expect(find.text('Undo'), findsOneWidget);
      await choose('Undo');
      expect((await saved()).notifyShellNotifications, isTrue);
      expect((await saved()).pushWhenClosed, isFalse);
    });

    testWidgets('toggles desktop notifications from notifications settings', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.notifications);

      final tile = find.widgetWithText(SwitchListTile, 'Desktop notifications');
      expect(tile, findsOneWidget);

      await tester.tap(tile);
      await tester.pumpAndSettle();

      expect(
        await SettingsService(db)
            .getBool(SettingKeys.terminalNotifications, defaultValue: true),
        isFalse,
      );
    });

    testWidgets('shows active subscription state when Pro is unlocked', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await SettingsService(db)
          .setBool(SettingKeys.monetizationProUnlocked, value: true);

      await _pumpSettingsScreen(tester, db: db);

      expect(find.text('Unlocked on this device'), findsOneWidget);
      expect(find.text('Active'), findsOneWidget);
    });

    testWidgets('shows lifetime state when Pro is unlocked via lifetime SKU', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final settings = SettingsService(db);
      await settings.setBool(SettingKeys.monetizationProUnlocked, value: true);
      await settings.setString(
        SettingKeys.monetizationActiveProductId,
        MonetizationProductIds.iosProLifetimeProd,
      );

      await _pumpSettingsScreen(tester, db: db);

      expect(find.text('Lifetime — unlocked on this device'), findsOneWidget);
      expect(find.text('Lifetime'), findsOneWidget);
    });

    testWidgets('theme mode and cursor style segmented controls persist', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.appearance);

      final themeSelector = find.byKey(
        const ValueKey('settings-theme-mode-selector'),
      );
      expect(themeSelector, findsOneWidget);
      await tester.tap(
        find.descendant(of: themeSelector, matching: find.text('Dark')),
      );
      await tester.pumpAndSettle();
      expect(
        await SettingsService(db).getString(SettingKeys.themeMode),
        'dark',
      );

      final cursorSelector = find.byKey(
        const ValueKey('settings-cursor-style-selector'),
      );
      await tester.scrollUntilVisible(
        cursorSelector,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: cursorSelector, matching: find.text('Bar')),
      );
      await tester.pumpAndSettle();
      expect(
        await SettingsService(db).getString(SettingKeys.cursorStyle),
        'bar',
      );
    });

    for (final family in ['monospace', 'JetBrains Mono', 'Custom Mono']) {
      testWidgets('font size preview uses $family', (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SettingsScreen)),
        );
        await container
            .read(fontFamilyNotifierProvider.notifier)
            .setFontFamily(family);
        await _openCategory(tester, SettingsCategory.appearance);
        await tester.scrollUntilVisible(
          find.text('Font size'),
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Font size'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        final preview = tester.widget<Text>(find.text('AaBbCc 0123 {}[]'));
        expect(preview.style!.fontFamily, family);
        expect(preview.style!.fontSize, 14);
      });
    }

    testWidgets('font size dialog accepts a size saved by chat zoom', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(tester, db: db);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsScreen)),
      );
      // Native chat pinch zoom commits up to 32 pt through the same notifier.
      await container.read(fontSizeNotifierProvider.notifier).setFontSize(28);
      await _openCategory(tester, SettingsCategory.appearance);
      await tester.scrollUntilVisible(
        find.text('Font size'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Font size'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect(slider.value, 28);
      expect(slider.max, 32);
      expect(find.text('28 pt'), findsWidgets);
    });

    testWidgets('displays font family option', (tester) async {
      final semantics = tester.ensureSemantics();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.appearance);

      await tester.scrollUntilVisible(
        find.text('Font family'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      expect(find.text('Font family'), findsOneWidget);
      expect(find.text('System Monospace'), findsOneWidget);
      await tester.tap(find.text('Font family'));
      await tester.pumpAndSettle();
      expect(
        tester.getSemantics(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.widgetWithText(ListTile, 'System Monospace'),
          ),
        ),
        isSemantics(isSelected: true),
      );
      expect(
        tester.getSemantics(find.widgetWithText(ListTile, 'JetBrains Mono')),
        isSemantics(isSelected: false),
      );
      semantics.dispose();
      await tester.tap(find.text('JetBrains Mono'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold)),
      );
      expect(container.read(fontFamilyNotifierProvider), 'JetBrains Mono');
    });

    testWidgets('displays about section with version', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appMetadataProvider.overrideWith(
              (ref) async => const AppMetadata(
                appName: 'MonkeySSH',
                version: '0.1.1',
                buildNumber: '123',
                versionCodename: 'Allen\'s Swamp Monkey',
              ),
            ),
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await _openCategory(tester, SettingsCategory.about);

      expect(find.text('App version'), findsOneWidget);
      expect(find.text('0.1.1 "Allen\'s Swamp Monkey" (123)'), findsWidgets);
      expect(find.text('GitHub'), findsOneWidget);
      expect(find.text('App Review Demo'), findsOneWidget);
      expect(find.text('Licenses'), findsOneWidget);
    });

    testWidgets('navigates to App Review demo from About', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: '/settings/app-review-demo',
            name: Routes.appReviewDemo,
            builder: (context, state) =>
                const Scaffold(body: Text('App Review demo destination')),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();

      await _openCategory(tester, SettingsCategory.about);

      await tester.tap(find.text('App Review Demo'));
      await tester.pumpAndSettle();

      expect(find.text('App Review demo destination'), findsOneWidget);
    });

    testWidgets('displays preview metadata when available', (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appMetadataProvider.overrideWith(
              (ref) async => const AppMetadata(
                appName: 'MonkeySSH',
                version: '0.1.1',
                buildNumber: '123',
                versionCodename: 'Allen\'s Swamp Monkey',
                pullRequestNumber: '175',
                pullRequestTitle: 'Show PR metadata in settings',
              ),
            ),
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await _openCategory(tester, SettingsCategory.about);

      expect(find.text('Preview build'), findsOneWidget);
      expect(
        find.text('PR #175: Show PR metadata in settings'),
        findsOneWidget,
      );
    });

    testWidgets('shows security setup actions when auth is not configured', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.security);

      expect(find.text('Set up app lock'), findsOneWidget);
      expect(find.text('Biometric authentication'), findsOneWidget);
      expect(find.text('Auto-lock timeout'), findsOneWidget);
      expect(find.text('Change PIN'), findsNothing);
      expect(find.text('Set up app lock first'), findsOneWidget);
      expect(
        find.text('Biometric hardware not supported on this device'),
        findsOneWidget,
      );
    });

    testWidgets('keeps setup actions disabled while auth state is loading', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(_UnknownAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );

      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      final setupTile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Set up app lock'),
      );
      expect(setupTile.onTap, isNull);
      expect(find.text('Checking security status'), findsNWidgets(3));
    });

    testWidgets('navigates to auth setup from the settings entry point', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: '/auth-setup',
            name: Routes.authSetup,
            builder: (context, state) =>
                const Scaffold(body: Text('Auth setup destination')),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: MaterialApp.router(routerConfig: router),
        ),
      );

      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      await tester.tap(find.text('Set up app lock'));
      await tester.pumpAndSettle();

      expect(find.text('Auth setup destination'), findsOneWidget);
    });

    testWidgets(
      'disables biometric toggle when support exists but enrollment is missing',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              authServiceProvider.overrideWithValue(
                _SupportedButUnavailableAuthService(),
              ),
              authStateProvider.overrideWith(MockAuthStateNotifier.new),
            ],
            child: const MaterialApp(home: SettingsScreen()),
          ),
        );

        await tester.pumpAndSettle();
        await _openCategory(tester, SettingsCategory.security);

        expect(find.text('Biometric authentication'), findsOneWidget);
        final biometricTile = find.widgetWithText(
          SwitchListTile,
          'Biometric authentication',
        );
        expect(biometricTile, findsOneWidget);
        final tile = tester.widget<SwitchListTile>(biometricTile);
        expect(tile.value, isFalse);
        expect(tile.onChanged, isNull);
        expect(
          find.text(
            'Enroll fingerprint or face in system settings before enabling',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets('shows biometric re-check action after enrollment guidance', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(
              _SupportedButUnavailableAuthService(),
            ),
            authStateProvider.overrideWith(_UnlockedAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );

      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      final biometricTile = find.widgetWithText(
        SwitchListTile,
        'Biometric authentication',
      );
      final tile = tester.widget<SwitchListTile>(biometricTile);
      expect(tile.onChanged, isNull);
      expect(
        find.text(
          'Enroll fingerprint or face in system settings, then return and re-check',
        ),
        findsOneWidget,
      );
      expect(find.text('Re-check biometric status'), findsOneWidget);
    });

    testWidgets('updates biometric toggle state immediately after tapping', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final authService = _ToggleableBiometricAuthService();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(authService),
            authStateProvider.overrideWith(_UnlockedAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );

      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      final biometricTile = find.widgetWithText(
        SwitchListTile,
        'Biometric authentication',
      );
      expect(tester.widget<SwitchListTile>(biometricTile).value, isFalse);

      tester.widget<SwitchListTile>(biometricTile).onChanged!(true);
      await tester.pumpAndSettle();

      expect(authService.biometricEnabled, isTrue);
      expect(tester.widget<SwitchListTile>(biometricTile).value, isTrue);
      expect(find.text('Use fingerprint or face to unlock'), findsOneWidget);
    });

    testWidgets(
      'keeps change PIN dialog open when the current PIN is incorrect',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final authService = _ChangePinAuthService();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              authServiceProvider.overrideWithValue(authService),
              authStateProvider.overrideWith(_UnlockedAuthStateNotifier.new),
            ],
            child: const MaterialApp(home: SettingsScreen()),
          ),
        );

        await tester.pumpAndSettle();
        await _openCategory(tester, SettingsCategory.security);

        await tester.tap(find.text('Change PIN'));
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Current PIN'),
          '0000',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'New PIN'),
          '123456',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, 'Confirm new PIN'),
          '123456',
        );

        await tester.tap(find.widgetWithText(FilledButton, 'Change'));
        await tester.pumpAndSettle();

        expect(authService.changePinCallCount, 1);
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text('Current PIN is incorrect'), findsOneWidget);
        expect(find.text('PIN changed successfully'), findsNothing);
      },
    );

    testWidgets('closes the change PIN dialog after a successful change', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final authService = _ChangePinAuthService()..shouldSucceed = true;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(authService),
            authStateProvider.overrideWith(_UnlockedAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      await tester.tap(find.text('Change PIN'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<AlertDialog>(find.byType(AlertDialog)).scrollable,
        isTrue,
      );
      final currentPinField = tester.widget<TextField>(
        find.descendant(
          of: find.widgetWithText(TextFormField, 'Current PIN'),
          matching: find.byType(TextField),
        ),
      );
      expect(currentPinField.autofocus, isTrue);
      expect(currentPinField.textInputAction, TextInputAction.next);

      await tester.enterText(
        find.widgetWithText(TextFormField, 'Current PIN'),
        '1234',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'New PIN'),
        '567890',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Confirm new PIN'),
        '567890',
      );

      await tester.testTextInput.receiveAction(TextInputAction.done);
      // The dialog's fields rebuild while its route animates out, so the
      // controllers must outlive the pop.
      await tester.pumpAndSettle();

      expect(authService.changePinCallCount, 1);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('PIN changed successfully'), findsOneWidget);
    });

    testWidgets(
      'Security & Privacy includes a Privacy Policy link tile under privacy',
      (tester) async {
        final previousLauncher = UrlLauncherPlatform.instance;
        final launcher = _RecordingUrlLauncher();
        UrlLauncherPlatform.instance = launcher;
        addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);

        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.security);

        await tester.scrollUntilVisible(find.text('Privacy Policy'), 200);
        await tester.tap(find.text('Privacy Policy'));
        await tester.pumpAndSettle();

        expect(launcher.launchedUrls, [
          'https://github.com/depollsoft/MonkeySSH/blob/main/docs/privacy-policy.md',
        ]);
      },
    );

    testWidgets(
      'Agents extension rows match settings secondary styling and rounded chevron',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db);
        await _openCategory(tester, SettingsCategory.agents);

        for (final key in const [
          ValueKey('settings-acp-custom-providers'),
          ValueKey('settings-acp-mcp-servers'),
        ]) {
          final tileFinder = find.byKey(key);
          await tester.scrollUntilVisible(tileFinder, 200);
          final tile = tester.widget<ListTile>(tileFinder);
          final trailingIcon = tile.trailing! as Icon;
          expect(trailingIcon.icon, Icons.chevron_right_rounded);
          final leadingIcon = tile.leading! as Icon;
          expect(leadingIcon.color, isNotNull);
          final subtitle = tile.subtitle! as Text;
          expect(subtitle.style?.color, equals(leadingIcon.color));
        }
      },
    );

    testWidgets('recovers the change PIN dialog after unexpected failures', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final reportedErrors = <FlutterErrorDetails>[];
      final originalOnError = FlutterError.onError;
      FlutterError.onError = reportedErrors.add;
      addTearDown(() => FlutterError.onError = originalOnError);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(
              _ThrowingChangePinAuthService(),
            ),
            authStateProvider.overrideWith(_UnlockedAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );

      await tester.pumpAndSettle();
      await _openCategory(tester, SettingsCategory.security);

      await tester.tap(find.text('Change PIN'));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.widgetWithText(TextFormField, 'Current PIN'),
        '1234',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'New PIN'),
        '567890',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Confirm new PIN'),
        '567890',
      );

      await tester.tap(find.widgetWithText(FilledButton, 'Change'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Could not change PIN. Try again.'), findsOneWidget);
      expect(reportedErrors, hasLength(1));
      final cancelButton = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'Cancel'),
      );
      expect(cancelButton.onPressed, isNotNull);
    });

    testWidgets('displays Android background reliability controls', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.terminal);

      expect(find.text('Battery optimization'), findsOneWidget);
      expect(find.text('Enabled'), findsOneWidget);
      expect(
        find.textContaining(
          'Foreground notifications alone are not always enough on Android.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('shows loading state before battery optimization resolves', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final completer = Completer<bool?>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            _backgroundSshChannel,
            (call) => switch (call.method) {
              'isBatteryOptimizationIgnored' => completer.future,
              'requestDisableBatteryOptimization' => Future<bool>.value(true),
              _ => Future<Object?>.value(),
            },
          );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pump();
      await _openCategory(tester, SettingsCategory.terminal, settle: false);

      final batteryOptimizationTile = find.widgetWithText(
        ListTile,
        'Battery optimization',
      );
      expect(
        find.descendant(
          of: batteryOptimizationTile,
          matching: find.text('Loading...'),
        ),
        findsOneWidget,
      );
      expect(
        find.text('Checking Android battery optimization status...'),
        findsOneWidget,
      );
      final tile = tester.widget<ListTile>(batteryOptimizationTile);
      expect(tile.onTap, isNull);

      completer.complete(false);
      await tester.pumpAndSettle();
    });

    testWidgets('shows unavailable state when battery status cannot be read', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            _backgroundSshChannel,
            (call) async => switch (call.method) {
              'isBatteryOptimizationIgnored' => throw PlatformException(
                code: 'failed',
              ),
              'requestDisableBatteryOptimization' => true,
              _ => null,
            },
          );

      await _pumpSettingsScreen(tester, db: db);
      await _openCategory(tester, SettingsCategory.terminal);

      expect(find.text('Unavailable'), findsOneWidget);
      expect(
        find.text('Could not determine battery optimization status right now.'),
        findsOneWidget,
      );
      final tile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Battery optimization'),
      );
      expect(tile.onTap, isNull);
    });

    testWidgets(
      'initial sync retries, cancels and rechecks before replacing a phone library',
      (tester) async {
        tester.view
          ..physicalSize = const Size(360, 640)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final secrets = SecretEncryptionService.forTesting();
        final hosts = HostRepository(db, secrets);
        final repo = NearbySyncRepository(
          db,
          hosts,
          KeyRepository(db, secrets),
          secrets,
        );
        Future<int> addHost(String name) => hosts.insert(
          HostsCompanion.insert(
            label: name,
            hostname: 'host.test',
            username: 'user',
          ),
        );
        await addHost('private');
        final code = NearbyGroup.generate();
        var available = false;
        Completer<void>? stalledPeer;
        final sync = NearbySyncController(
          repo,
          billing: _paidBilling(),
          networkFactory:
              ({
                required group,
                required snapshot,
                required accept,
                required onReceipt,
                required onError,
              }) {
                final network = _NearbyNetwork();
                when(network.start).thenAnswer((_) async {});
                when(network.sync).thenAnswer((_) async {
                  if (group.previewOnly && available) {
                    await accept(const {});
                    await stalledPeer?.future;
                  }
                });
                return network;
              },
        )..setAllowed(allowed: true);
        addTearDown(sync.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) =>
                        InitialSyncDialog(controller: sync, code: code),
                  ),
                  child: const Text('Preview'),
                ),
              ),
            ),
          ),
        );
        Future<void> tap(String label) async {
          final target = find.text(label);
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        await tap('Preview');
        expect(find.textContaining('No paired device replied'), findsOneWidget);
        available = true;
        stalledPeer = Completer<void>();
        await tester.tap(find.text('Retry'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 31));
        await tester.pumpAndSettle();
        stalledPeer.complete();
        stalledPeer = null;
        expect(find.text('private'), findsNothing);
        expect(
          find.bySemanticsLabel('Hosts on this device, 1'),
          findsOneWidget,
        );
        expect(find.bySemanticsLabel('Hosts in the group, 0'), findsOneWidget);
        await tap('Use the existing group’s library');
        await tap('Continue');
        expect(
          find.textContaining('Remove 1 item from this device'),
          findsOneWidget,
        );
        await tap('Cancel');
        expect(sync.enabled, isFalse);
        expect(await hosts.getAll(), hasLength(1));

        await tap('Preview');
        sync.setAllowed(allowed: false);
        await tester.pumpAndSettle();
        expect(find.text('Initial sync'), findsNothing);
        expect(sync.enabled, isFalse);
        sync.setAllowed(allowed: true);

        await tap('Preview');
        stalledPeer = Completer<void>();
        final dialogContext = tester.element(find.byType(InitialSyncDialog));
        await tester.tap(find.text('Join group'));
        await tester.pump();
        unawaited(
          showDialog<void>(
            context: dialogContext,
            builder: (context) => AlertDialog(
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Dismiss sheet'),
                ),
              ],
            ),
          ),
        );
        stalledPeer.complete();
        stalledPeer = null;
        await tester.pumpAndSettle();
        await tap('Dismiss sheet');
        expect(sync.enabled, isFalse);
        expect(find.text('Retry'), findsOneWidget);
        await tap('Retry');
        await tap('Use the existing group’s library');
        await tap('Continue');
        await addHost('later');
        await tap('Replace device library');
        expect(find.textContaining('Review a fresh preview'), findsOneWidget);
        expect(sync.enabled, isFalse);
        expect(await hosts.getAll(), hasLength(2));
        await tap('Retry');
        expect(find.text('Join group'), findsOneWidget);
        await tap('Use the existing group’s library');
        await tap('Continue');
        expect(
          find.textContaining('Remove 2 items from this device'),
          findsOneWidget,
        );
        await tap('Replace device library');
        expect(sync.enabled, isTrue);
        expect(await hosts.getAll(), isEmpty);
      },
    );

    testWidgets(
      'Mac joins by text without a camera, confirms trust and hides the key on focus loss',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final secrets = SecretEncryptionService.forTesting();
        final repo = NearbySyncRepository(
          db,
          HostRepository(db, secrets),
          KeyRepository(db, secrets),
          secrets,
        );
        final network = _NearbyNetwork();
        when(network.start).thenAnswer((_) async {});
        final sync = NearbySyncController(
          repo,
          billing: _paidBilling(),
          networkFactory:
              ({
                required group,
                required snapshot,
                required accept,
                required onReceipt,
                required onError,
              }) {
                if (group.previewOnly) {
                  final reader = _NearbyNetwork();
                  when(reader.start).thenAnswer((_) async {});
                  when(reader.sync).thenAnswer((_) async {
                    expect(await snapshot(), isEmpty);
                    await accept(const {});
                  });
                  return reader;
                }
                when(network.sync).thenAnswer((_) async => onReceipt());
                return network;
              },
        )..setAllowed(allowed: true);
        addTearDown(sync.dispose);
        await _pumpSettingsScreen(
          tester,
          db: db,
          pro: true,
          nearby: sync,
          viewport: const Size(990, 710),
          initialCategory: SettingsCategory.transfer,
        );
        Future<void> tap(String label) async {
          final target = find.text(label);
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        await tap('Nearby sync');
        await tap('Enter code');
        expect(find.text('Keep your pairing code private'), findsOneWidget);
        await tap('Enter code');
        expect(find.byType(MobileScanner), findsNothing);
        expect(find.text('Enter pairing code'), findsOneWidget);
        final input = find.byWidgetPredicate(
          (widget) =>
              widget is TextField &&
              widget.decoration?.labelText == 'Private code',
        );
        expect(tester.widget<TextField>(input).obscureText, isTrue);
        await tester.enterText(input, 'incorrect');
        await tap('Continue');
        expect(find.text('Check the code and try again.'), findsOneWidget);
        final code = NearbyGroup.generate();
        final manual = NearbyGroup(code).manualCode;
        await tester.enterText(input, manual.toLowerCase());
        await tap('Continue');
        expect(sync.enabled, isFalse);
        expect(find.text('Trust this group?'), findsOneWidget);
        await tap('Preview libraries');
        expect(sync.enabled, isFalse);
        expect(find.text('Initial sync'), findsOneWidget);
        expect(find.text('Merge both libraries'), findsOneWidget);
        await tap('Use this device’s library');
        await tap('Continue');
        expect(find.text('Replace group library?'), findsOneWidget);
        expect(sync.enabled, isFalse);
        await tap('Back');
        await tap('Use the existing group’s library');
        await tap('Continue');
        expect(find.text('Replace device library?'), findsOneWidget);
        expect(sync.enabled, isFalse);
        await tap('Back');
        await tap('Merge both libraries');
        await tap('Join group');
        expect(await sync.pairingCode(), code);
        await tap('Sync now');
        expect(find.textContaining('Last device reply'), findsOneWidget);
        await tap('Pair another device');
        expect(find.bySemanticsLabel('Private pairing code'), findsNothing);
        await tap('Show code');
        expect(find.bySemanticsLabel('Private pairing code'), findsOneWidget);
        await tap('Show text code');
        final groups = manual.split(' ');
        final shown = groups.first;
        final spoken = 'Group 1 of 7, ${shown.split('').join(' ')}';
        expect(find.text(shown), findsOneWidget);
        expect(find.bySemanticsLabel(shown), findsNothing);
        expect(find.bySemanticsLabel(spoken), findsNothing);
        await tap('Screen reader access');
        expect(
          find.textContaining('speak this private code aloud'),
          findsOneWidget,
        );
        expect(find.bySemanticsLabel(spoken), findsNothing);
        await tap('Allow reading');
        for (final (i, group) in groups.indexed) {
          expect(
            find.bySemanticsLabel(
              'Group ${i + 1} of 7, ${group.split('').join(' ')}',
            ),
            findsOneWidget,
          );
        }
        await tap('Hide from screen reader');
        expect(find.bySemanticsLabel(spoken), findsNothing);
        await tap('Screen reader access');
        await tap('Allow reading');
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(find.text(shown), findsNothing);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(find.text(shown), findsNothing);
        expect(find.bySemanticsLabel(spoken), findsNothing);
        await tap('Show code');
        expect(find.text(shown), findsOneWidget);
        expect(find.bySemanticsLabel(spoken), findsNothing);
        await tap('Done');
        await tap('Leave sync group');
        await tap('Leave group');
        expect(sync.enabled, isFalse);
        expect(
          await SettingsService(db).getString(SettingKeys.nearbySyncKey),
          isNull,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
      timeout: const Timeout(Duration(minutes: 2)),
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    testWidgets(
      'free desktop users can enter a code without a camera or a purchase',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _pumpSettingsScreen(tester, db: db, pro: false);
        await _openCategory(tester, SettingsCategory.transfer);
        await tester.tap(find.text('Nearby sync'));
        await tester.pumpAndSettle();
        expect(find.text('Scan code'), findsNothing);
        expect(find.text('Start group'), findsNothing);
        expect(find.textContaining('private keys'), findsOneWidget);
        await tester.tap(find.text('Enter code'));
        await tester.pumpAndSettle();
        expect(find.text('Keep your pairing code private'), findsOneWidget);
        await tester.tap(find.text('Enter code'));
        await tester.pumpAndSettle();
        expect(find.text('Enter pairing code'), findsOneWidget);
        expect(find.byType(MobileScanner), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(
          await SettingsService(db).getString(SettingKeys.nearbySyncKey),
          isNull,
        );
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.linux,
      }),
    );

    testWidgets('Mac offers camera pairing only after a privacy reminder', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(
        tester,
        db: db,
        pro: true,
        viewport: const Size(480, 400),
      );
      await _openCategory(tester, SettingsCategory.transfer);
      await tester.tap(find.text('Nearby sync'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Scan code'));
      await tester.tap(find.text('Scan code'));
      await tester.pumpAndSettle();
      final result = buildSettingsSearchIndex(pushAvailable: false)
          .singleWhere((e) => e.title == 'Nearby sync');
      expect(result.matches('Enter code'), isTrue);
      expect(result.matches('Show text code'), isTrue);
      expect(result.matches('Scan code'), isTrue);
      expect(find.text('Use camera'), findsOneWidget);
      expect(find.byType(MobileScanner), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        await SettingsService(db).getString(SettingKeys.nearbySyncKey),
        isNull,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('create a group, request a reply, then leave it', (
      tester,
    ) async {
      const privacy = MethodChannel('xyz.depollsoft.monkeyssh/pairing_privacy');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final protection = <bool>[];
      messenger.setMockMethodCallHandler(privacy, (call) async {
        protection.add(call.arguments as bool);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(privacy, null));
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final secrets = SecretEncryptionService.forTesting();
      final repo = NearbySyncRepository(
        db,
        HostRepository(db, secrets),
        KeyRepository(db, secrets),
        secrets,
      );
      final network = _NearbyNetwork();
      when(network.start).thenAnswer((_) async {});
      final sync = NearbySyncController(
        repo,
        billing: _paidBilling(),
        networkFactory:
            ({
              required group,
              required snapshot,
              required accept,
              required onReceipt,
              required onError,
            }) {
              when(network.sync).thenAnswer((_) async => onReceipt());
              return network;
            },
      )..setAllowed(allowed: true);
      addTearDown(sync.dispose);
      await _pumpSettingsScreen(tester, db: db, pro: true, nearby: sync);
      await _openCategory(tester, SettingsCategory.transfer);
      await tester.tap(find.text('Nearby sync'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start group'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Private pairing code'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.bySemanticsLabel('Private pairing code'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.bySemanticsLabel('Private pairing code'), findsOneWidget);
      await tester.tap(find.text('Show text code'));
      await tester.pumpAndSettle();
      final manual = NearbyGroup(await sync.pairingCode()).manualCode;
      expect(find.text(manual.split(' ').first), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sync now'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Last device reply'), findsOneWidget);
      verify(network.sync).called(1);
      final pair = tester
          .widget<ListTile>(
            find.widgetWithText(ListTile, 'Pair another device'),
          )
          .onTap!;
      pair();
      pair();
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Private pairing code'), findsOneWidget);
      expect(protection, [true, false, true]);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Private pairing code'), findsNothing);
      await tester.tap(find.text('Leave sync group'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Leave group'));
      await tester.pumpAndSettle();
      expect(find.text('Nearby sync'), findsOneWidget);
      expect(protection, [true, false, true, false]);
      verify(network.close).called(1);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets(
      'pairing scanner stays hidden when capture protection is unavailable',
      (tester) async {
        const privacy = MethodChannel(
          'xyz.depollsoft.monkeyssh/pairing_privacy',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final protection = <bool>[];
        final response = Completer<bool>();
        messenger.setMockMethodCallHandler(privacy, (call) async {
          protection.add(call.arguments as bool);
          return response.future;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(privacy, null));
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(tester, db: db, pro: true);
        await _openCategory(tester, SettingsCategory.transfer);
        await tester.tap(find.text('Nearby sync'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Scan code'));
        await tester.pumpAndSettle();
        expect(protection, [true]);
        expect(find.byType(MobileScanner), findsNothing);
        response.complete(false);
        await tester.pumpAndSettle();
        expect(find.byType(MobileScanner), findsNothing);
        expect(find.textContaining('Pause screen recording'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(protection, [true, false]);
        expect(
          await SettingsService(db).getString(SettingKeys.nearbySyncKey),
          isNull,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('nearby sync explains what travels before pairing', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(tester, db: db, pro: true);
      await _openCategory(tester, SettingsCategory.transfer);
      expect(find.text('Export app data'), findsOneWidget);
      await tester.tap(find.text('Nearby sync'));
      await tester.pumpAndSettle();
      expect(find.textContaining('private keys'), findsOneWidget);
      expect(find.text('Scan code'), findsOneWidget);
      expect(find.text('Start group'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        await SettingsService(db).getString(SettingKeys.nearbySyncKey),
        isNull,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets(
      'app data export shows unreadable secrets without reporting an error',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        const message =
            'Cannot export: re-enter the password for host "Alpha" '
            'and the private key for SSH key "Alpha key".';
        final transferService = _MockSecureTransferService();
        when(
          () => transferService.createFullMigrationPayload(
            transferPassphrase: 'transfer-passphrase',
          ),
        ).thenAnswer((_) async => throw const FormatException(message));
        try {
          await _pumpSettingsScreen(
            tester,
            db: db,
            pro: true,
            transferService: transferService,
            settle: false,
          );
          await _openCategory(tester, SettingsCategory.transfer, settle: false);
          await tester.tap(find.text('Export app data'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('Export passphrase'), findsOneWidget);
          await tester.enterText(
            find.widgetWithText(TextField, 'Transfer passphrase'),
            'transfer-passphrase',
          );
          final reportedErrors = <FlutterErrorDetails>[];
          final originalOnError = FlutterError.onError;
          addTearDown(() => FlutterError.onError = originalOnError);
          FlutterError.onError = reportedErrors.add;
          try {
            await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
            await tester.pump();
            // Exercise a frame during dismissal, when the TextField still needs
            // its controller, then finish the dialog and SnackBar animations.
            await tester.pump(const Duration(milliseconds: 100));
            await tester.pump(const Duration(milliseconds: 200));
            await tester.pump();
          } finally {
            FlutterError.onError = originalOnError;
          }

          expect(
            reportedErrors,
            isEmpty,
            reason: reportedErrors.map((error) => error.toString()).join('\n'),
          );

          verify(
            () => transferService.createFullMigrationPayload(
              transferPassphrase: 'transfer-passphrase',
            ),
          ).called(1);
          expect(find.widgetWithText(SnackBar, message), findsOneWidget);
          expect(find.text('Export failed. Try again.'), findsNothing);
          expect(find.byType(AlertDialog), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          final navigators = find.byType(Navigator);
          if (navigators.evaluate().isNotEmpty) {
            tester
                .state<NavigatorState>(navigators.first)
                .popUntil((route) => route.isFirst);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    testWidgets('import refreshes settings and shared entity providers', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      var hostBuilds = 0;
      var keyBuilds = 0;
      var groupBuilds = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            // main.dart pins one service instance, so a reload must not rely
            // on recreating settingsServiceProvider.
            settingsServiceProvider.overrideWithValue(SettingsService(db)),
            authServiceProvider.overrideWithValue(FakeAuthService()),
            authStateProvider.overrideWith(MockAuthStateNotifier.new),
            themeModeNotifierProvider.overrideWith(StaticThemeModeNotifier.new),
            terminalThemesApplyToAppNotifierProvider.overrideWith(
              StaticTerminalThemesApplyToAppNotifier.new,
            ),
            fontSizeNotifierProvider.overrideWith(StaticFontSizeNotifier.new),
            fontFamilyNotifierProvider.overrideWith(
              StaticFontFamilyNotifier.new,
            ),
            cursorStyleNotifierProvider.overrideWith(
              StaticCursorStyleNotifier.new,
            ),
            bellSoundNotifierProvider.overrideWith(StaticBellSoundNotifier.new),
            terminalThemeSettingsProvider.overrideWith(
              StaticTerminalThemeSettingsNotifier.new,
            ),
            allHostsProvider.overrideWith((ref) {
              hostBuilds += 1;
              return Stream.value(<Host>[]);
            }),
            allKeysProvider.overrideWith((ref) {
              keyBuilds += 1;
              return Stream.value(<SshKey>[]);
            }),
            allGroupsProvider.overrideWith((ref) {
              groupBuilds += 1;
              return Stream.value(<Group>[]);
            }),
          ],
          child: const MaterialApp(
            home: Stack(children: [SettingsScreen(), EntityProviderProbe()]),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final initialHostBuilds = hostBuilds;
      final initialKeyBuilds = keyBuilds;
      final initialGroupBuilds = groupBuilds;
      final container = ProviderScope.containerOf(
        tester.element(find.byType(EntityProviderProbe)),
      );

      expect(
        await container
            .read(terminalNotificationsNotifierProvider.notifier)
            .initializedValue(),
        isTrue,
      );
      expect(
        await container
            .read(shellCompletionsNotifierProvider.notifier)
            .initializedValue(),
        isTrue,
      );
      await container
          .read(secureTransferServiceProvider)
          .importFullMigrationPayload(
            payload: TransferPayload(
              type: TransferPayloadType.fullMigration,
              schemaVersion: 1,
              createdAt: DateTime.utc(2026),
              data: const {
                'settings': {
                  SettingKeys.terminalNotifications: 'false',
                  SettingKeys.shellCompletions: 'false',
                },
              },
            ),
            mode: MigrationImportMode.replace,
          );
      invalidateSyncedDataProviders(container.invalidate);
      expect(
        await container
            .read(terminalNotificationsNotifierProvider.notifier)
            .initializedValue(),
        isFalse,
      );
      expect(
        await container
            .read(shellCompletionsNotifierProvider.notifier)
            .initializedValue(),
        isFalse,
      );
      container
        ..read(allHostsProvider)
        ..read(allKeysProvider)
        ..read(allGroupsProvider);
      await tester.pump();

      expect(hostBuilds, greaterThan(initialHostBuilds));
      expect(keyBuilds, greaterThan(initialKeyBuilds));
      expect(groupBuilds, greaterThan(initialGroupBuilds));
    });

    test('Agent window mode search keywords cover every catalog agent', () {
      final entry = buildSettingsSearchIndex(pushAvailable: true)
          .singleWhere((candidate) => candidate.title == 'Agent window mode');
      for (final descriptor in agentCatalog) {
        expect(
          entry.matches(descriptor.identity.label),
          isTrue,
          reason: 'Expected search match for ${descriptor.identity.label}',
        );
        expect(
          entry.matches(descriptor.identity.commandName),
          isTrue,
          reason:
              'Expected search match for ${descriptor.identity.commandName}',
        );
      }
    });

    testWidgets(
      'Hide screen in app switcher defaults off without app lock and persists toggle',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(
          tester,
          db: db,
          authState: AuthState.notConfigured,
        );
        await _openCategory(tester, SettingsCategory.security);

        final tileFinder = find.widgetWithText(
          SwitchListTile,
          'Hide screen in app switcher',
        );
        await tester.scrollUntilVisible(
          tileFinder,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();

        expect(tester.widget<SwitchListTile>(tileFinder).value, isFalse);
        expect(find.text('App switcher preview stays visible'), findsOneWidget);

        await tester.tap(tileFinder);
        await tester.pumpAndSettle();

        expect(tester.widget<SwitchListTile>(tileFinder).value, isTrue);
        expect(
          find.text('Covers MonkeySSH in the app switcher'),
          findsOneWidget,
        );
        expect(
          await SettingsService(db)
              .getBool(SettingKeys.appSwitcherPrivacyCover),
          isTrue,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'Hide screen in app switcher defaults on when app lock is enabled',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        await _pumpSettingsScreen(
          tester,
          db: db,
          authState: AuthState.unlocked,
        );
        await _openCategory(tester, SettingsCategory.security);

        final tileFinder = find.widgetWithText(
          SwitchListTile,
          'Hide screen in app switcher',
        );
        await tester.scrollUntilVisible(
          tileFinder,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pumpAndSettle();

        expect(tester.widget<SwitchListTile>(tileFinder).value, isTrue);
        expect(
          find.text('Covers MonkeySSH in the app switcher'),
          findsOneWidget,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('Hide screen in app switcher is hidden on desktop', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await _pumpSettingsScreen(tester, db: db, authState: AuthState.unlocked);
      await _openCategory(tester, SettingsCategory.security);
      expect(find.text('Hide screen in app switcher'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });
}
