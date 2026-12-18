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
    testWidgets('mute expires on screen without changing the switches', (
      tester,
    ) async {
      var now = DateTime(2026, 12, 12, 23, 30);
      final controller = _FakeController(
        const PushNotificationState(available: true, loaded: true),
      );
      var prefs = const HostNotificationPrefs(agentFinished: false);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pushClockProvider.overrideWithValue(() => now),
            pushNotificationControllerProvider.overrideWith(() => controller),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, setState) => HostNotificationsSection(
                    sessionKind: HostSessionKind.monkeyMux,
                    sessionName: null,
                    prefs: prefs,
                    onChanged: (value) => setState(() => prefs = value),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Mute this host'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('1 hour'));
      await tester.tap(find.text('1 hour'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Muted until'), findsOneWidget);
      expect(
        prefs.mutedUntilMs,
        DateTime(2026, 12, 13, 0, 30).millisecondsSinceEpoch,
      );
      expect(find.textContaining('Muted until Dec 13'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('host-notify-agentAttention')),
        findsNothing,
      );
      final customize = find.text('Customize');
      await tester.ensureVisible(customize);
      await tester.pumpAndSettle();
      await tester.tap(customize);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('host-notify-agentAttention')),
            )
            .value,
        isTrue,
      );
      now = now.add(const Duration(minutes: 30));
      await tester.pump(const Duration(minutes: 30));
      await tester.pumpAndSettle();
      expect(find.textContaining('Muted until Dec 13'), findsNothing);
      expect(find.textContaining('Muted until'), findsOneWidget);
      now = now.add(const Duration(minutes: 30));
      await tester.pump(const Duration(minutes: 30));
      await tester.pumpAndSettle();
      expect(find.text('Unmute'), findsNothing);
      expect(find.text('Mute this host'), findsOneWidget);
      expect(prefs.agentFinished, isFalse);
      expect(controller.enableCalls, 0);
    });

    testWidgets(
      'large type keeps one deadline and only warns the offline registered host',
      (tester) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final now = DateTime(2026, 12, 13, 14);
        const label = 'Dev box · Pacific staging workspace';
        final controller = _FakeController(
          const PushNotificationState(
            available: true,
            loaded: true,
            enabled: true,
            registeredHostIds: {1},
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pushNotificationControllerProvider.overrideWith(() => controller),
              pushHostLinksProvider.overrideWithValue(() => []),
              pushClockProvider.overrideWithValue(() => now),
            ],
            child: MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.6),
                  alwaysUse24HourFormat: true,
                ),
                child: child!,
              ),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      for (final id in [1, 2])
                        HostNotificationsSection(
                          hostLabel: id == 1 ? label : 'Second host',
                          hostId: id,
                          sessionKind: HostSessionKind.monkeyMux,
                          sessionName: null,
                          prefs: const HostNotificationPrefs().withMuteUntil(
                            now.add(const Duration(hours: 1)),
                          ),
                          onChanged: (_) {},
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Muted until 15:00'), findsNWidgets(2));
        expect(find.text('Unmute'), findsNWidgets(2));
        expect(find.textContaining('Offline.'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('Unmute Dev box')), findsOneWidget);
        expect(find.text('Agent needs you'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    testWidgets(
      'offline mute follows existing registration after startup changes',
      (tester) async {
        final now = DateTime(2026, 12, 13, 12);
        final controller = _FakeController(
          const PushNotificationState(
            available: true,
            loaded: true,
            enabled: true,
            registeredHostIds: {1, 2, 3, 4},
            disabledHostIds: {3},
            linkedHostIds: {4},
          ),
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pushNotificationControllerProvider.overrideWith(() => controller),
              pushClockProvider.overrideWithValue(() => now),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: Column(
                    children: [
                      for (final id in [1, 2, 3, 4])
                        HostAlertControls(
                          key: ValueKey(id),
                          hostId: id,
                          hostLabel: 'Host $id',
                          sessionKind: id == 2
                              ? HostSessionKind.tmux
                              : HostSessionKind.shell,
                          prefs: const HostNotificationPrefs().withMuteUntil(
                            now.add(const Duration(hours: 1)),
                          ),
                          onChanged: (_) {},
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        for (final id in [1, 2, 3, 4]) {
          expect(
            find.descendant(
              of: find.byKey(ValueKey(id)),
              matching: find.textContaining('Offline.'),
            ),
            id <= 2 ? findsOneWidget : findsNothing,
          );
        }
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    for (final direction in TextDirection.values) {
      testWidgets(
        'preset and duration labels align at large text in $direction',
        (tester) async {
          tester.view
            ..devicePixelRatio = 1
            ..physicalSize = const Size(320, 740);
          addTearDown(tester.view.reset);
          tester.platformDispatcher.textScaleFactorTestValue = 1.6;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                builder: (context, child) =>
                    Directionality(textDirection: direction, child: child!),
                home: Scaffold(
                  body: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: HostAlertControls(
                      prefs: const HostNotificationPrefs(),
                      sessionKind: HostSessionKind.monkeyMux,
                      hostLabel: 'Dev box',
                      onChanged: (_) => fail(
                        'Opening or cancelling a menu must not change alerts',
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          double start(String label) {
            final rect = tester.getRect(find.text(label));
            return direction == TextDirection.ltr ? rect.left : rect.right;
          }

          for (final label in [
            'Only when you need me',
            'All completions',
            'All activity',
            'Off',
            'Customize',
          ]) {
            expect(
              start(label),
              closeTo(start('Mute this host'), 1),
              reason: label,
            );
          }
          await tester.tap(find.text('Mute this host'));
          await tester.pumpAndSettle();
          for (final label in ['15 minutes', '1 hour', '8 hours', '24 hours']) {
            expect(
              start(label),
              closeTo(start('Mute Dev box?'), 1),
              reason: label,
            );
            final row = find.ancestor(
              of: find.text(label),
              matching: find.byType(SimpleDialogOption),
            );
            expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
          }
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(find.byType(SimpleDialog), findsNothing);
        },
      );
    }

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
      await tester.ensureVisible(find.text('Turn on'));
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
      // Recovery stays visible even with the individual switches collapsed.
      final customize = find.byKey(const ValueKey('host-notify-customize'));
      await tester.ensureVisible(customize);
      await tester.pumpAndSettle();
      await tester.tap(customize);
      await tester.pumpAndSettle();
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
          'Google Play could not verify MonkeySSH. Check your connection. '
          'Push may be unavailable outside Google Play.',
        ),
        findsOneWidget,
      );
      expect(find.text('Turn on'), findsNothing);
      final retry = find.widgetWithText(OutlinedButton, 'Try again');
      await tester.ensureVisible(retry);
      await tester.pumpAndSettle();
      await tester.tap(retry.hitTestable());
      await tester.pump();
      expect(controller.enableCalls, 1);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
