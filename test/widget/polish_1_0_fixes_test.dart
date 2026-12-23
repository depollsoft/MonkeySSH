// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_native_preview.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/app_review_demo_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/presentation/screens/app_review_demo_screen.dart';
import 'package:monkeyssh/presentation/screens/transfer_screen.dart';
import 'package:monkeyssh/presentation/widgets/connection_preview_snippet.dart';
import 'package:monkeyssh/presentation/widgets/terminal_theme_picker.dart';
import 'package:monkeyssh/presentation/widgets/theme_preview_card.dart';

import '../helpers/tooltip_finder.dart';

class _MockTerminalThemeService extends Mock implements TerminalThemeService {}

class _FakePinAuthService extends AuthService {
  String? verifiedPin;

  @override
  Future<bool> isAuthEnabled() async => true;

  @override
  Future<AuthMethod> getAuthMethod() async => AuthMethod.pin;

  @override
  Future<bool> verifyPin(String pin) async {
    verifiedPin = pin;
    return pin == '123456';
  }
}

void main() {
  group('TerminalThemePicker polish', () {
    final customTheme = TerminalThemes.all.first.copyWith(
      id: 'custom_test_theme',
      name: 'My Custom Theme',
      isCustom: true,
    );

    testWidgets(
      'adds Clear search and Close theme picker tooltips and friendly delete error',
      (tester) async {
        final service = _MockTerminalThemeService();
        when(() => service.deleteCustomTheme(customTheme.id))
            .thenThrow(StateError('disk permission denied'));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              terminalThemeServiceProvider.overrideWithValue(service),
              allTerminalThemesProvider.overrideWith(
                (ref) async => [customTheme, ...TerminalThemes.all],
              ),
              customTerminalThemesProvider.overrideWith(
                (ref) async => [customTheme],
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (context) => FilledButton(
                    onPressed: () {
                      showThemePickerDialog(
                        context: context,
                        currentThemeId: customTheme.id,
                      );
                    },
                    child: const Text('Open picker'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();

        expect(findTooltip('Close theme picker'), findsOneWidget);

        await tester.enterText(find.byType(TextField), 'My Custom');
        await tester.pump();

        expect(findTooltip('Clear search'), findsOneWidget);

        // Long-press the custom theme card to open delete actions.
        final customCard = find.ancestor(
          of: find.text('My Custom Theme').last,
          matching: find.byType(ThemePreviewCard),
        );
        await tester.longPress(customCard);
        await tester.pumpAndSettle();

        await tester.tap(find.text('Delete theme'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await tester.pumpAndSettle();

        expect(
          find.text('Could not delete "My Custom Theme". Try again.'),
          findsOneWidget,
        );
        expect(find.textContaining('disk permission denied'), findsNothing);
      },
    );
  });

  group('AppReviewDemoScreen dark-mode contrast', () {
    testWidgets('uses onPrimaryContainer for loaded pill and step badges', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appReviewDemoPreparedProvider.overrideWith((ref) async => true),
          ],
          child: MaterialApp(
            theme: FluttyTheme.light,
            darkTheme: FluttyTheme.dark,
            themeMode: ThemeMode.dark,
            home: const AppReviewDemoScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scheme = FluttyTheme.dark.colorScheme;
      final loadedText = tester.widget<Text>(find.text('Loaded'));
      expect(loadedText.style?.color, equals(scheme.onPrimaryContainer));

      await tester.scrollUntilVisible(find.text('1'), 200);
      final stepText = tester.widget<Text>(find.text('1'));
      expect(stepText.style?.color, equals(scheme.onPrimaryContainer));
      final avatar = tester.widget<CircleAvatar>(
        find.ancestor(of: find.text('1'), matching: find.byType(CircleAvatar)),
      );
      expect(avatar.backgroundColor, equals(scheme.primaryContainer));
    });
  });

  group('ConnectionPreviewSnippet RepaintBoundary', () {
    testWidgets(
      'wraps active CircularProgressIndicator and LinearProgressIndicator in RepaintBoundary',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ConnectionPreviewSnippet(
                endpoint: 'user@host:22',
                nativeAcpPreviewSnapshot: AcpNativePreviewSnapshot(
                  lines: const [
                    AcpNativePreviewLine(
                      kind: AcpNativePreviewKind.tool,
                      text: 'Running tests',
                      active: true,
                    ),
                  ],
                  indeterminate: true,
                ),
              ),
            ),
          ),
        );

        final spinner = find.byType(CircularProgressIndicator);
        expect(spinner, findsOneWidget);
        final spinnerBox = find.ancestor(
          of: spinner,
          matching: find.byType(SizedBox),
        );
        expect(
          tester
              .element(spinnerBox.first)
              .findAncestorWidgetOfExactType<RepaintBoundary>(),
          isNotNull,
        );

        final bar = find.byType(LinearProgressIndicator);
        expect(bar, findsOneWidget);
        expect(
          tester.element(bar).findAncestorWidgetOfExactType<RepaintBoundary>(),
          isNotNull,
        );
      },
    );
  });

  group('transfer_screen dialogs polish', () {
    testWidgets(
      'passphrase dialog has visibility tooltip and submits on keyboard done',
      (tester) async {
        String? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => FilledButton(
                  onPressed: () async {
                    result = await showTransferPassphraseDialog(
                      context: context,
                      title: 'Export passphrase',
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(findTooltip('Show passphrase'), findsOneWidget);
        await tester.tap(findTooltip('Show passphrase'));
        await tester.pump();
        expect(findTooltip('Hide passphrase'), findsOneWidget);

        await tester.enterText(find.byType(TextField), '  my-secret  ');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();

        expect(result, 'my-secret');
      },
    );

    testWidgets(
      'PIN dialog autofocuses, enforces digits-only maxLength 8, and submits on done',
      (tester) async {
        final authService = _FakePinAuthService();
        bool? authorized;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => FilledButton(
                  onPressed: () async {
                    authorized = await authorizeSensitiveTransferExport(
                      context: context,
                      authService: authService,
                      readAuthState: () => AuthState.unlocked,
                      reason: 'Test auth',
                    );
                  },
                  child: const Text('Auth'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Auth'));
        await tester.pumpAndSettle();

        final textField = tester.widget<TextField>(find.byType(TextField));
        expect(textField.autofocus, isTrue);
        expect(textField.maxLength, 8);
        expect(
          textField.inputFormatters,
          contains(isA<FilteringTextInputFormatter>()),
        );

        // Non-digits should be stripped by the digitsOnly formatter.
        await tester.enterText(find.byType(TextField), '12ab34cd56');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();

        expect(authService.verifiedPin, '123456');
        expect(authorized, isTrue);
      },
    );
  });
}
