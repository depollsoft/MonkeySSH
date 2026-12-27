// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/keys_screen.dart';
import 'package:monkeyssh/presentation/widgets/key_details_sheet.dart';

final _testKey = SshKey(
  id: 1,
  name: 'My Ed25519 Key',
  keyType: 'ed25519',
  publicKey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5',
  privateKey: 'test-private-key-material',
  fingerprint: 'SHA256:AB:CD:EF:01',
  createdAt: DateTime(2026),
);

class _FakeKeyRevealAuthService extends AuthService {
  _FakeKeyRevealAuthService({
    this.authEnabled = false,
    this.method = AuthMethod.none,
  });

  final bool authEnabled;
  final AuthMethod method;

  @override
  Future<bool> isAuthEnabled() async => authEnabled;

  @override
  Future<AuthMethod> getAuthMethod() async => method;

  @override
  Future<bool> verifyPin(String pin) async => pin == '123456';
}

class _FixedAuthStateNotifier extends AuthStateNotifier {
  _FixedAuthStateNotifier(this._state);

  final AuthState _state;

  @override
  AuthState build() => _state;
}

ProviderScope _buildKeyScreen({
  AuthService? authService,
  AuthState authState = AuthState.notConfigured,
  ThemeMode themeMode = ThemeMode.light,
}) => ProviderScope(
  overrides: [
    allKeysProvider.overrideWith((ref) => Stream.value([_testKey])),
    authServiceProvider.overrideWithValue(
      authService ?? _FakeKeyRevealAuthService(),
    ),
    authStateProvider.overrideWith(() => _FixedAuthStateNotifier(authState)),
  ],
  child: MaterialApp(
    theme: FluttyTheme.light,
    darkTheme: FluttyTheme.dark,
    themeMode: themeMode,
    home: const KeysScreen(),
  ),
);

/// Registers tests from keys_screen_test.dart.
void registerWidgetKeysScreenTests() {
  group('keys_screen', () {
    group('KeysScreen', () {
      testWidgets('explains key choices in the empty state', (tester) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allKeysProvider.overrideWith(
                (ref) => Stream.value(const <SshKey>[]),
              ),
            ],
            child: const MaterialApp(home: KeysScreen()),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('no keys yet'), findsOneWidget);
        expect(find.textContaining('saving server passwords'), findsOneWidget);
        expect(find.text('Generate Key'), findsOneWidget);
        expect(find.text('Import Key'), findsOneWidget);
      });
    });

    group('private key clipboard gating', () {
      final clipboardWrites = <String>[];

      setUp(() {
        clipboardWrites.clear();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                final args = call.arguments as Map<Object?, Object?>;
                clipboardWrites.add(args['text']! as String);
              }
              return null;
            });
      });

      tearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      testWidgets(
        'private key is hidden by default when the details sheet opens',
        (tester) async {
          await tester.pumpWidget(_buildKeyScreen());
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          expect(
            find.text('Private key hidden. Tap "Reveal Private Key" to view.'),
            findsOneWidget,
          );
          expect(find.text('Copy Private Key'), findsNothing);
        },
      );

      testWidgets(
        'Copy Private Key button only appears after the user explicitly '
        'reveals the private key',
        (tester) async {
          // Use a taller viewport so the bottom sheet content is fully visible.
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          tester.view.physicalSize = const Size(800, 1200);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(_buildKeyScreen());
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          expect(find.text('Copy Private Key'), findsNothing);

          await tester.tap(find.text('Reveal Private Key'));
          await tester.pumpAndSettle();

          expect(find.text('Copy Private Key'), findsOneWidget);
        },
      );

      testWidgets(
        'canceling the confirmation dialog does not copy the private key '
        'to the clipboard',
        (tester) async {
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          tester.view.physicalSize = const Size(800, 1200);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(_buildKeyScreen());
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Reveal Private Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Copy Private Key'));
          await tester.pumpAndSettle();

          expect(find.text('Copy private key?'), findsOneWidget);

          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();

          expect(clipboardWrites, isEmpty);
          expect(find.text('Copied'), findsNothing);
        },
      );

      testWidgets(
        'confirming the dialog copies the private key to the clipboard',
        (tester) async {
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          tester.view.physicalSize = const Size(800, 1200);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(_buildKeyScreen());
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Reveal Private Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Copy Private Key'));
          await tester.pumpAndSettle();

          expect(find.text('Copy private key?'), findsOneWidget);
          expect(
            find.textContaining('Private keys are sensitive'),
            findsOneWidget,
          );

          await tester.tap(find.text('Copy'));
          await tester.pumpAndSettle();

          expect(clipboardWrites, ['test-private-key-material']);
          // The sheet itself confirms the copy; a snackbar would sit behind it.
          expect(
            find.descendant(
              of: find.byType(SshKeyDetailsSheet),
              matching: find.text('Copied'),
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'auth on and refused keeps private key hidden, omits Copy button, and leaves clipboard untouched',
        (tester) async {
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          tester.view.physicalSize = const Size(800, 1200);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            _buildKeyScreen(
              authService: _FakeKeyRevealAuthService(
                authEnabled: true,
                method: AuthMethod.pin,
              ),
              authState: AuthState.unlocked,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Reveal Private Key'));
          await tester.pumpAndSettle();

          expect(find.text('Enter PIN'), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();

          expect(
            find.text('Private key hidden. Tap "Reveal Private Key" to view.'),
            findsOneWidget,
          );
          expect(find.text('test-private-key-material'), findsNothing);
          expect(find.text('Copy Private Key'), findsNothing);
          expect(clipboardWrites, isEmpty);
        },
      );

      testWidgets(
        'auth on and accepted reveals the private key and shows Copy button',
        (tester) async {
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          tester.view.physicalSize = const Size(800, 1200);
          tester.view.devicePixelRatio = 1.0;

          await tester.pumpWidget(
            _buildKeyScreen(
              authService: _FakeKeyRevealAuthService(
                authEnabled: true,
                method: AuthMethod.pin,
              ),
              authState: AuthState.unlocked,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          await tester.tap(find.text('Reveal Private Key'));
          await tester.pumpAndSettle();

          expect(find.text('Enter PIN'), findsOneWidget);
          await tester.enterText(find.byType(TextField), '123456');
          await tester.tap(find.text('Confirm'));
          await tester.pumpAndSettle();

          expect(find.text('test-private-key-material'), findsOneWidget);
          expect(find.text('Copy Private Key'), findsOneWidget);
        },
      );

      testWidgets(
        'details sheet uses legible dark-mode key type color and SafeArea',
        (tester) async {
          await tester.pumpWidget(_buildKeyScreen(themeMode: ThemeMode.dark));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));

          await tester.tap(find.text('My Ed25519 Key'));
          await tester.pumpAndSettle();

          final keyTypeText = tester.widget<Text>(
            find.descendant(
              of: find.byType(SshKeyDetailsSheet),
              matching: find.text('ED25519'),
            ),
          );
          expect(
            keyTypeText.style?.color,
            FluttyTheme.dark.colorScheme.onPrimaryContainer,
          );
          final safeArea = tester.widget<SafeArea>(
            find.descendant(
              of: find.byType(SshKeyDetailsSheet),
              matching: find.byType(SafeArea),
            ),
          );
          expect(safeArea.top, isFalse);
          expect(safeArea.bottom, isTrue);
        },
      );
    });
  });
}
