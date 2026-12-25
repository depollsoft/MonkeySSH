// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/presentation/screens/upgrade_screen.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../helpers/mocks.dart';
import '../helpers/recording_url_launcher.dart';
import '../helpers/test_fixtures.dart';

MonetizationOffer _monthlyOffer({
  String productId = 'monkeyssh_pro_monthly',
  double price = 5,
  String? trialLabel,
}) => MonetizationOffer(
  id: 'monthly',
  productId: productId,
  billingPeriod: MonetizationBillingPeriod.monthly,
  planLabel: 'Monthly',
  priceLabel: '\$${price.toStringAsFixed(2)}',
  displayPriceLabel: '\$${price.toStringAsFixed(2)} / month',
  rawPrice: price,
  currencyCode: 'USD',
  currencySymbol: r'$',
  introductoryOfferLabel: trialLabel,
);

MonetizationOffer _annualOffer({
  String productId = 'monkeyssh_pro_annual',
  double price = 50,
  String? trialLabel,
}) => MonetizationOffer(
  id: 'annual',
  productId: productId,
  billingPeriod: MonetizationBillingPeriod.annual,
  planLabel: 'Annual',
  priceLabel: '\$${price.toStringAsFixed(2)}',
  displayPriceLabel: '\$${price.toStringAsFixed(2)} / year',
  rawPrice: price,
  currencyCode: 'USD',
  currencySymbol: r'$',
  introductoryOfferLabel: trialLabel,
);

/// Both plans under one product id, told apart by their offer ids.
List<MonetizationOffer> _sharedProductOffers({String? trialLabel}) => [
  _monthlyOffer(
    productId: 'monkeyssh_pro',
    price: 4.99,
    trialLabel: trialLabel,
  ),
  _annualOffer(
    productId: 'monkeyssh_pro',
    price: 49.99,
    trialLabel: trialLabel,
  ),
];

Future<MockMonetizationService> _pumpUpgrade(
  WidgetTester tester,
  MonetizationState state, {
  UpgradeScreen screen = const UpgradeScreen(),
  ThemeData? darkTheme,
}) async {
  final service = createMockMonetizationService(state: state);
  // Loaded plans need no refresh, so an unstubbed call fails the test.
  if (state.offers.isEmpty) {
    when(service.refreshCatalog).thenAnswer((_) async {});
  }
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        monetizationServiceProvider.overrideWithValue(service),
        monetizationStateProvider.overrideWith((ref) => Stream.value(state)),
      ],
      child: MaterialApp(
        darkTheme: darkTheme,
        themeMode: darkTheme == null ? ThemeMode.light : ThemeMode.dark,
        home: screen,
      ),
    ),
  );
  await tester.pump();
  return service;
}

void main() {
  group('external links', () {
    late RecordingUrlLauncher launcher;

    setUp(() => launcher = installRecordingUrlLauncher());

    Future<void> showUpgrade(WidgetTester tester) async {
      await _pumpUpgrade(tester, freeMonetizationState);
      await tester.pumpAndSettle();
    }

    for (final link in [
      (
        button: 'Privacy Policy',
        label: 'the privacy policy',
        platform: TargetPlatform.android,
      ),
      (
        button: 'Terms of Use (EULA)',
        label: 'the Terms of Use',
        platform: TargetPlatform.iOS,
      ),
      (
        button: 'Manage subscription',
        label: 'the subscription management page',
        platform: TargetPlatform.android,
      ),
    ]) {
      for (final throwsException in [false, true]) {
        testWidgets(
          '${link.button} reports ${throwsException ? 'an exception' : 'a refused launch'}',
          (tester) async {
            launcher.launchResult = () async {
              if (throwsException) {
                throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
              }
              return false;
            };
            await showUpgrade(tester);
            await tester.scrollUntilVisible(
              find.text(link.button).hitTestable(),
              250,
            );
            await tester.tap(find.text(link.button));
            await tester.pumpAndSettle();

            expect(launcher.opened, hasLength(1));
            expect(launcher.mode, PreferredLaunchMode.externalApplication);
            expect(launcher.canLaunchCalls, 0);
            expect(find.text('Could not open ${link.label}.'), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
          variant: TargetPlatformVariant.only(link.platform),
        );
      }

      testWidgets('${link.button} handles a launch failure after disposal', (
        tester,
      ) async {
        final launch = Completer<bool>();
        launcher.launchResult = () => launch.future;
        await showUpgrade(tester);
        await tester.scrollUntilVisible(
          find.text(link.button).hitTestable(),
          250,
        );
        await tester.tap(find.text(link.button));
        await tester.pumpWidget(const SizedBox.shrink());
        launch.completeError(PlatformException(code: 'ACTIVITY_NOT_FOUND'));
        await tester.pump();

        expect(launcher.opened, hasLength(1));
        expect(launcher.mode, PreferredLaunchMode.externalApplication);
        expect(tester.takeException(), isNull);
      }, variant: TargetPlatformVariant.only(link.platform));
    }

    testWidgets(
      'omits Apple EULA link on non-Apple platforms',
      (tester) async {
        await showUpgrade(tester);
        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(find.text('Terms of Use (EULA)'), findsNothing);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.linux,
        TargetPlatform.windows,
      }),
    );

    testWidgets(
      'shows Apple EULA link on Apple platforms',
      (tester) async {
        await showUpgrade(tester);
        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(find.text('Terms of Use (EULA)'), findsOneWidget);
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }),
    );

    testWidgets(
      'management launches when the visibility query would return false',
      (tester) async {
        await showUpgrade(tester);
        await tester.scrollUntilVisible(
          find.text('Manage subscription').hitTestable(),
          250,
        );
        await tester.tap(find.text('Manage subscription'));
        await tester.pumpAndSettle();

        expect(launcher.opened, [
          'https://play.google.com/store/account/subscriptions',
        ]);
        expect(launcher.mode, PreferredLaunchMode.externalApplication);
        expect(launcher.canLaunchCalls, 0);
        expect(find.byType(SnackBar), findsNothing);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  testWidgets('feature-triggered paywall leads with the blocked action', (
    tester,
  ) async {
    await _pumpUpgrade(
      tester,
      freeMonetizationState,
      screen: const UpgradeScreen(
        feature: MonetizationFeature.autoConnectAutomation,
        blockedAction: 'Run this auto-connect workflow',
        blockedOutcome:
            'Unlock Pro to run saved commands or snippets automatically.',
      ),
    );

    expect(find.text('Run this auto-connect workflow'), findsOneWidget);
    expect(
      find.text('Unlock Pro to run saved commands or snippets automatically.'),
      findsOneWidget,
    );
    expect(
      find.text('Auto-connect automation is part of MonkeySSH Pro'),
      findsNothing,
    );
  });

  testWidgets('shows subscription legal details and policy links', (
    tester,
  ) async {
    await _pumpUpgrade(
      tester,
      freeMonetizationState.copyWith(offers: [_monthlyOffer()]),
    );

    expect(find.text('subscription details'), findsOneWidget);
    expect(find.textContaining('auto-renewable'), findsOneWidget);
    expect(find.textContaining('renew every month'), findsOneWidget);
    expect(find.text('Privacy Policy'), findsOneWidget);
    expect(find.text('Terms of Use (EULA)'), findsNothing);

    await tester.scrollUntilVisible(find.text('Parallel native chats'), 300);
    await tester.pumpAndSettle();
    expect(find.text('Parallel native chats'), findsOneWidget);
    expect(find.text('Recent terminal sessions'), findsOneWidget);
    expect(find.textContaining('fork active sessions'), findsOneWidget);
  });

  testWidgets('plan cards stay legible in dark mode', (tester) async {
    final darkTheme = ThemeData.dark(useMaterial3: true);
    await _pumpUpgrade(
      tester,
      proMonetizationState.copyWith(
        offers: [_monthlyOffer(), _annualOffer()],
        activeProductId: 'monkeyssh_pro_monthly',
        activeOfferId: 'monthly',
      ),
      darkTheme: darkTheme,
    );
    final annualSavingsFinder = find.text(
      'Annual is the best value - save about 17% compared with paying monthly.',
    );
    await tester.scrollUntilVisible(annualSavingsFinder, 300);
    await tester.pumpAndSettle();
    final annualSavingsBanner = tester.widget<Text>(annualSavingsFinder);
    await tester.scrollUntilVisible(find.text('Monthly'), 300);
    await tester.pumpAndSettle();

    final monthlyCardFinder = find.ancestor(
      of: find.text('Monthly'),
      matching: find.byType(Card),
    );
    final monthlyCard = tester.widget<Card>(monthlyCardFinder);
    final monthlyTitle = tester.widget<Text>(find.text('Monthly').first);
    final monthlyShape = monthlyCard.shape! as RoundedRectangleBorder;
    final annualCard = tester.widget<Card>(
      find.ancestor(of: find.text('Annual'), matching: find.byType(Card)),
    );
    final annualShape = annualCard.shape! as RoundedRectangleBorder;
    final currentPill = tester.widget<Text>(find.text('Current'));
    final currentAction = tester.widget<Text>(find.text('Manage current plan'));
    final bestValuePill = tester.widget<Text>(
      find.text('Best value - Save 17%'),
    );
    final annualAction = tester.widget<Text>(find.text('Switch to Annual'));

    expect(find.byType(RadioListTile<String>), findsNothing);
    expect(
      find.descendant(
        of: monthlyCardFinder,
        matching: find.byType(FilledButton),
      ),
      findsNothing,
    );
    expect(monthlyTitle.style?.color, equals(darkTheme.colorScheme.onSurface));
    expect(monthlyShape.side.color, equals(darkTheme.colorScheme.primary));
    expect(monthlyShape.side.width, 3);
    expect(annualShape.side.color, equals(darkTheme.colorScheme.outline));
    expect(annualShape.side.width, 1);
    expect(find.text('Current'), findsOneWidget);
    expect(
      currentPill.style?.color,
      equals(darkTheme.colorScheme.onPrimaryContainer),
    );
    expect(
      currentAction.style?.color,
      equals(darkTheme.colorScheme.onPrimaryContainer),
    );
    expect(
      annualSavingsBanner.style?.color,
      equals(darkTheme.colorScheme.onSecondaryContainer),
    );
    expect(
      bestValuePill.style?.color,
      equals(darkTheme.colorScheme.onSecondaryContainer),
    );
    expect(annualAction.style?.color, equals(darkTheme.colorScheme.onSurface));
  });

  testWidgets('shows switch action for a different plan when subscribed', (
    tester,
  ) async {
    await _pumpUpgrade(
      tester,
      proMonetizationState.copyWith(
        offers: _sharedProductOffers(),
        activeProductId: 'monkeyssh_pro',
        activeOfferId: 'monthly',
      ),
    );
    await tester.scrollUntilVisible(find.text('Manage current plan'), 300);
    await tester.pumpAndSettle();

    expect(find.text('Manage current plan'), findsOneWidget);
    expect(find.text('Switch to Annual'), findsOneWidget);
  });

  testWidgets('highlights annual savings and best value copy', (tester) async {
    await _pumpUpgrade(
      tester,
      freeMonetizationState.copyWith(offers: _sharedProductOffers()),
    );
    final annualSavingsFinder = find.text(
      'Annual is the best value - save about 17% compared with paying monthly.',
    );
    await tester.scrollUntilVisible(annualSavingsFinder, 300);
    await tester.pumpAndSettle();
    final annualSavingsBanner = tester.widget<Text>(annualSavingsFinder);
    await tester.scrollUntilVisible(find.text('Best value - Save 17%'), 300);
    await tester.pumpAndSettle();

    expect(find.text('Best value - Save 17%'), findsOneWidget);
    final bestValuePill = tester.widget<Text>(
      find.text('Best value - Save 17%'),
    );
    final theme = ThemeData.light(useMaterial3: true);
    expect(
      annualSavingsBanner.style?.color,
      equals(theme.colorScheme.onSecondaryContainer),
    );
    expect(
      bestValuePill.style?.color,
      equals(theme.colorScheme.onSecondaryContainer),
    );
  });

  testWidgets('shared trial copy mentions monthly and annual plans', (
    tester,
  ) async {
    const trialLabel = '2 weeks free trial for eligible new customers';
    await _pumpUpgrade(
      tester,
      freeMonetizationState.copyWith(
        offers: _sharedProductOffers(trialLabel: trialLabel),
      ),
    );
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('shared-intro-offer-label')),
      300,
    );
    await tester.pumpAndSettle();

    expect(find.textContaining(trialLabel), findsWidgets);
    final sharedIntroText = tester.widget<Text>(
      find.descendant(
        of: find.byKey(const ValueKey('shared-intro-offer-label')),
        matching: find.textContaining(trialLabel),
      ),
    );
    expect(sharedIntroText.data, contains('monthly and annual'));
  });

  testWidgets('shows inline store progress while processing loaded plans', (
    tester,
  ) async {
    await _pumpUpgrade(
      tester,
      freeMonetizationState.copyWith(
        offers: [_monthlyOffer(productId: 'monkeyssh_pro', price: 4.99)],
        isLoading: true,
      ),
    );

    expect(find.byKey(const ValueKey('store-progress-banner')), findsOneWidget);
    expect(find.textContaining('Processing your request with'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  for (final result in [
    const MonetizationActionResult.cancelled('Purchase cancelled.'),
    const MonetizationActionResult.failure(
      'Could not start the purchase flow.',
    ),
    const MonetizationActionResult.success('Purchased Pro.'),
  ]) {
    for (final disposeBeforeCompletion in [false, true]) {
      testWidgets(
        'purchase result with disposed=$disposeBeforeCompletion: ${result.message}',
        (tester) async {
          final purchase = Completer<MonetizationActionResult>();
          final service = await _pumpUpgrade(
            tester,
            freeMonetizationState.copyWith(offers: [_monthlyOffer()]),
          );
          when(() => service.purchaseOffer('monthly'))
              .thenAnswer((_) => purchase.future);
          await tester.scrollUntilVisible(find.text('Subscribe monthly'), 300);
          await tester.tap(find.text('Subscribe monthly'));
          await tester.pump();

          if (disposeBeforeCompletion) {
            await tester.pumpWidget(const SizedBox.shrink());
          }
          purchase.complete(result);
          await tester.pump();

          if (!disposeBeforeCompletion) {
            expect(find.text(result.message), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'shows lifetime ownership info and hides recurring plan actions',
    (tester) async {
      final service = await _pumpUpgrade(
        tester,
        proMonetizationState.copyWith(
          offers: [_monthlyOffer()],
          activeProductId: MonetizationProductIds.iosProLifetimeProd,
          entitlementUpdatedAt: DateTime(2026, 4, 10),
        ),
      );
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.byKey(const ValueKey('lifetime-status-banner')),
        find.byType(ListView),
        const Offset(0, -200),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('lifetime-status-banner')),
        findsOneWidget,
      );
      await tester.fling(find.byType(ListView), const Offset(0, -1200), 1000);
      await tester.pumpAndSettle();
      expect(find.text('MonkeySSH Pro Lifetime'), findsOneWidget);
      expect(
        find.textContaining('Unlocked with a one-time purchase on'),
        findsOneWidget,
      );
      expect(find.text('choose a plan'), findsNothing);
      expect(find.text('Monthly'), findsNothing);
      expect(find.textContaining('cancel future renewals'), findsWidgets);
      expect(find.text('Subscribe monthly'), findsNothing);
      expect(find.text('Switch to Monthly'), findsNothing);
      expect(find.text('Subscribe lifetime'), findsNothing);
      expect(find.text('Switch to Lifetime'), findsNothing);
      verifyNever(service.refreshCatalog);
    },
  );

  group('catalog refresh and retry', () {
    testWidgets(
      'refreshes catalog on mount when empty and renders Retry button',
      (tester) async {
        final service = await _pumpUpgrade(
          tester,
          freeMonetizationState.copyWith(
            lastError: 'Could not reach the store.',
          ),
        );
        await tester.pumpAndSettle();

        verify(service.refreshCatalog).called(1);

        final retryFinder = find.widgetWithText(OutlinedButton, 'Retry');
        await tester.scrollUntilVisible(retryFinder, 300);
        await tester.pumpAndSettle();
        expect(retryFinder, findsOneWidget);

        await tester.tap(retryFinder);
        await tester.pump();
        verify(service.refreshCatalog).called(1);
      },
    );

    testWidgets('hides Retry button when billing is unsupported or loading', (
      tester,
    ) async {
      for (final state in [
        freeMonetizationState.copyWith(
          billingAvailability: MonetizationBillingAvailability.unsupported,
        ),
        freeMonetizationState.copyWith(isLoading: true),
      ]) {
        await _pumpUpgrade(tester, state);
        await tester.fling(find.byType(ListView), const Offset(0, -1000), 1000);
        await tester.pump();

        expect(find.widgetWithText(OutlinedButton, 'Retry'), findsNothing);
      }
    });
  });
}
