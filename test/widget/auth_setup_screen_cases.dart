import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/presentation/screens/auth_setup_screen.dart';

class _BiometricAvailableAuthService extends AuthService {
  @override
  Future<bool> isDeviceAuthSupported() async => true;

  @override
  Future<bool> isBiometricHardwareSupported() async => true;

  @override
  Future<List<BiometricType>> getAvailableBiometrics() async => [
    BiometricType.fingerprint,
  ];

  @override
  Future<BiometricAvailability> getBiometricAvailability() async =>
      const BiometricAvailability(
        isDeviceAuthSupported: true,
        isBiometricHardwareSupported: true,
        enrolledBiometrics: [BiometricType.fingerprint],
      );
}

class _DelayedPinService extends _BiometricAvailableAuthService {
  final saving = Completer<void>();

  @override
  Future<void> setupPin(String pin) => saving.future;

  @override
  Future<bool> isAuthEnabled() async => saving.isCompleted;
}

class _ThrowingPinService extends _BiometricAvailableAuthService {
  @override
  Future<void> setupPin(String pin) async =>
      throw StateError('keychain write failed');
}

class _BiometricSupportedAuthService extends AuthService {
  @override
  Future<bool> isDeviceAuthSupported() async => true;

  @override
  Future<bool> isBiometricHardwareSupported() async => true;

  @override
  Future<List<BiometricType>> getAvailableBiometrics() async => [];

  @override
  Future<BiometricAvailability> getBiometricAvailability() async =>
      const BiometricAvailability(
        isDeviceAuthSupported: true,
        isBiometricHardwareSupported: true,
        enrolledBiometrics: [],
      );
}

/// Registers tests from auth_setup_screen_test.dart.
void registerWidgetAuthSetupScreenTests() {
  group('auth_setup_screen', () {
    testWidgets('finishing a PIN save after leaving setup refreshes auth', (
      tester,
    ) async {
      final service = _DelayedPinService();
      final container = ProviderContainer.test(
        overrides: [authServiceProvider.overrideWithValue(service)],
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: AuthSetupScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('PIN Code'));
      await tester.pumpAndSettle();
      for (final button in ['Next', 'Complete']) {
        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(ElevatedButton, button));
        await tester.pump();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      service.saving.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(container.read(authStateProvider), AuthState.locked);
    });

    for (final keyboard in [false, true]) {
      testWidgets(
        'requires six digits to advance via ${keyboard ? 'keyboard' : 'Next'}',
        (tester) async {
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                authServiceProvider.overrideWithValue(
                  _BiometricAvailableAuthService(),
                ),
              ],
              child: const MaterialApp(home: AuthSetupScreen()),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('PIN Code'));
          await tester.pumpAndSettle();
          final nextButton = find.widgetWithText(ElevatedButton, 'Next');
          expect(tester.widget<ElevatedButton>(nextButton).onPressed, isNull);
          for (final pin in ['1234', '12345']) {
            await tester.enterText(find.byType(TextField), pin);
            await tester.pump();
            expect(tester.widget<ElevatedButton>(nextButton).onPressed, isNull);
            await tester.testTextInput.receiveAction(TextInputAction.done);
            await tester.pumpAndSettle();
            expect(find.text('Create PIN'), findsOneWidget);
            expect(find.text('PIN must be 6–8 digits'), findsOneWidget);
          }
          await tester.enterText(find.byType(TextField), '123456');
          await tester.pump();
          expect(
            tester.widget<ElevatedButton>(nextButton).onPressed,
            isNotNull,
          );
          if (keyboard) {
            await tester.testTextInput.receiveAction(TextInputAction.done);
          } else {
            await tester.tap(nextButton);
          }
          await tester.pumpAndSettle();
          expect(find.text('Enter your PIN again to confirm.'), findsOneWidget);
          expect(
            tester.widget<TextField>(find.byType(TextField)).controller!.text,
            isEmpty,
          );
          await tester.enterText(find.byType(TextField), '654321');
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.pumpAndSettle();
          expect(find.text('PINs do not match'), findsOneWidget);
          expect(
            tester.widget<TextField>(find.byType(TextField)).controller!.text,
            isEmpty,
          );
        },
      );
    }

    testWidgets('explains when biometrics are supported but not enrolled', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authServiceProvider.overrideWithValue(
              _BiometricSupportedAuthService(),
            ),
          ],
          child: const MaterialApp(home: AuthSetupScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Biometrics not ready'), findsOneWidget);
      expect(
        find.text(
          'Enroll fingerprint or face in system settings, then return and re-check',
        ),
        findsOneWidget,
      );
      expect(find.text('Re-check biometric status'), findsOneWidget);

      await tester.tap(find.text('PIN Code'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '123456');
      await tester.pump();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Next'));
      await tester.pumpAndSettle();

      expect(find.text('Enable biometrics'), findsOneWidget);
      final biometricSwitch = tester.widget<SwitchListTile>(
        find.widgetWithText(SwitchListTile, 'Enable biometrics'),
      );
      expect(biometricSwitch.onChanged, isNull);
      expect(
        find.text(
          'Enroll fingerprint or face in system settings, then return and re-check',
        ),
        findsOneWidget,
      );
    });

    testWidgets(
      'reports save error, shows SnackBar, and stays open when setupPin throws',
      (tester) async {
        final reportedErrors = <FlutterErrorDetails>[];
        final originalOnError = FlutterError.onError;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authServiceProvider.overrideWithValue(_ThrowingPinService()),
            ],
            child: const MaterialApp(home: AuthSetupScreen()),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('PIN Code'));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();
        await tester.tap(find.widgetWithText(ElevatedButton, 'Next'));
        await tester.pumpAndSettle();

        await tester.enterText(find.byType(TextField), '123456');
        await tester.pump();

        FlutterError.onError = reportedErrors.add;
        try {
          await tester.tap(find.widgetWithText(ElevatedButton, 'Complete'));
          await tester.pumpAndSettle();
        } finally {
          FlutterError.onError = originalOnError;
        }

        expect(reportedErrors, hasLength(1));
        expect(
          find.text('Could not save security settings. Try again.'),
          findsOneWidget,
        );
        expect(find.byType(AuthSetupScreen), findsOneWidget);
        expect(find.text('Enter your PIN again to confirm.'), findsOneWidget);
        expect(
          tester
              .widget<ElevatedButton>(
                find.widgetWithText(ElevatedButton, 'Complete'),
              )
              .onPressed,
          isNotNull,
        );
      },
    );
  });
}
