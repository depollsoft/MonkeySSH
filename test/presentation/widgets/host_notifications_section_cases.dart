import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/presentation/widgets/host_notifications_section.dart';

import '../../helpers/permission_channel_test_helper.dart';

class _FakeController extends PushNotificationController {
  _FakeController(this.initial);

  final PushNotificationState initial;
  int enableCalls = 0;

  @override
  Future<void> recheckPermission() async {
    state = state.copyWith(clearFailure: true);
  }

  @override
  PushNotificationState build() => initial;

  @override
  Future<PushSetupFailure?> enable() async {
    enableCalls++;
    return initial.failure;
  }
}

Future<_FakeController> _pump(
  WidgetTester tester,
  PushNotificationState state,
) async {
  final controller = _FakeController(state);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        pushNotificationControllerProvider.overrideWith(() => controller),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              HostNotificationsSection(
                sessionKind: HostSessionKind.monkeyMux,
                sessionName: 'build-box',
                prefs: const HostNotificationPrefs(),
                onChanged: (_) {},
              ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return controller;
}

/// Registers tests from host_notifications_section_test.dart.
void registerPresentationWidgetsHostNotificationsSectionTests() {
  group('host_notifications_section', () {
    testWidgets('push that is off offers to turn it on', (tester) async {
      final controller = await _pump(
        tester,
        const PushNotificationState(available: true, loaded: true),
      );

      expect(
        find.textContaining(
          'From MonkeyMux workspace build-box',
          findRichText: true,
        ),
        findsOneWidget,
      );
      expect(find.text('Push is off on this device'), findsOneWidget);
      await tester.tap(find.text('Turn on'));
      await tester.pump();
      expect(controller.enableCalls, 1);
    });

    testWidgets('iOS can open Settings and retry from the host editor', (
      tester,
    ) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(320, 760);
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final calls = answerPermissionChannel((_) async => true);
      final controller = await _pump(
        tester,
        const PushNotificationState(
          available: true,
          loaded: true,
          failure: PushSetupFailure.permissionDenied,
        ),
      );
      await tester.ensureVisible(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open Settings'));
      await tester.pump();
      expect(calls.single.method, 'openAppSettings');
      expect(controller.enableCalls, 0);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Check again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Check again'));
      await tester.pumpAndSettle();
      expect(controller.enableCalls, 0);
      await tester.ensureVisible(find.text('Turn on'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn on'));
      await tester.pump();
      expect(controller.enableCalls, 1);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('a previously enabled host shows revoked iOS permission', (
      tester,
    ) async {
      final calls = answerPermissionChannel((_) async => true);
      final controller = await _pump(
        tester,
        const PushNotificationState(
          available: true,
          loaded: true,
          enabled: true,
          failure: PushSetupFailure.permissionDenied,
        ),
      );
      expect(
        find.textContaining('running or closed', findRichText: true),
        findsNothing,
      );
      expect(find.text('Check again'), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, 'Open Settings'),
        findsOneWidget,
      );
      expect(find.byType(FilledButton), findsNothing);
      expect(
        tester.getTopLeft(find.text('Open Settings')).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('host-notify-push'))).dy,
        ),
      );
      expect(find.textContaining('Saved choice'), findsOneWidget);
      await tester.ensureVisible(find.text('Open Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open Settings'));
      await tester.pump();
      expect(calls.single.method, 'openAppSettings');
      expect(controller.enableCalls, 0);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('a failed opt-in says why and offers a retry', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final controller = await _pump(
        tester,
        const PushNotificationState(
          available: true,
          loaded: true,
          failure: PushSetupFailure.appCheckFailed,
        ),
      );

      expect(
        find.text(
          'Google Play could not verify this copy of MonkeySSH. Check your '
          'connection and try again. Copies from outside Google Play may not '
          'be able to use push.',
        ),
        findsOneWidget,
      );
      expect(find.text('Turn on'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(controller.enableCalls, 1);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
