import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_selection.dart';
import 'package:monkeyssh/presentation/widgets/push_notification_settings_section.dart';

import '../helpers/test_fixtures.dart';

class _PanePush extends PushNotificationController {
  _PanePush({required this.enabled});
  final bool enabled;
  int testsSent = 0;
  bool failNext = false;

  @override
  PushNotificationState build() => PushNotificationState(
    available: true,
    loaded: true,
    enabled: enabled,
    failure: enabled ? null : PushSetupFailure.permissionDenied,
  );

  @override
  Future<PushTestResult> sendTestWithResult() async {
    testsSent++;
    if (failNext) throw StateError('sync failed');
    return const PushTestResult(PushTestOutcome.sent);
  }
}

void main() {
  for (final direction in TextDirection.values) {
    for (final enabled in [true, false]) {
      testWidgets(
        'compact pane aligns controls and failure text ($direction, enabled=$enabled)',
        (tester) async {
          final controller = _PanePush(enabled: enabled);
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(951, 669);
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(tester.view.resetPhysicalSize);
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                pushNotificationsAvailableProvider.overrideWithValue(true),
                pushNotificationControllerProvider.overrideWith(
                  () => controller,
                ),
                allHostsProvider.overrideWith(
                  (ref) => Stream.value([testHost(label: 'build-box')]),
                ),
              ],
              child: MaterialApp(
                theme: FluttyTheme.dark,
                home: Scaffold(
                  body: MediaQuery(
                    data: const MediaQueryData(
                      size: Size(951, 669),
                      textScaler: TextScaler.linear(1.5),
                    ),
                    child: Directionality(
                      textDirection: direction,
                      child: const Center(
                        child: SizedBox(
                          width: 340,
                          child: SingleChildScrollView(
                            child: SettingsSelection(
                              target: SettingsControl.sendTest,
                              child: PushNotificationSettingsSection(),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final pane = tester.getRect(
            find.byType(PushNotificationSettingsSection),
          );
          expect(pane.width, 340);
          double start(Finder target) {
            final rect = tester.getRect(target);
            return direction == TextDirection.ltr
                ? rect.left - pane.left
                : pane.right - rect.right;
          }

          expect(
            start(find.text('Notify me when the app is closed')),
            closeTo(16, 1),
          );
          final highlighted = find.byKey(
            const ValueKey(SettingsControl.sendTest),
          );
          expect(
            find.descendant(
              of: highlighted,
              matching: find.byKey(
                ValueKey(
                  enabled ? 'push-settings-test' : 'push-settings-enabled',
                ),
              ),
            ),
            findsOneWidget,
          );
          expect(controller.testsSent, 0);
          if (enabled) {
            expect(start(find.text('build-box')), closeTo(16, 1));
            final test = find.byKey(const ValueKey('push-settings-test'));
            await tester.ensureVisible(test);
            await tester.pumpAndSettle();
            expect(start(find.text('Send test notification')), closeTo(16, 1));
            expect(tester.getSize(test).height, greaterThanOrEqualTo(48));
            await tester.tap(test);
            await tester.pumpAndSettle();
            expect(controller.testsSent, 1);
            await tester.pump(const Duration(seconds: 6));
            Finder result(PushTestOutcome outcome) => find.descendant(
              of: test,
              matching: find.text(pushTestOutcomeMessage(outcome)),
            );
            expect(result(PushTestOutcome.sent), findsOneWidget);
            controller.failNext = true;
            await tester.ensureVisible(test);
            await tester.pumpAndSettle();
            await tester.tap(test);
            await tester.pumpAndSettle();
            expect(result(PushTestOutcome.failed), findsOneWidget);
            expect(result(PushTestOutcome.sent), findsNothing);
            expect(tester.widget<ListTile>(test).enabled, isTrue);
          } else {
            expect(
              start(find.textContaining('Allow them in system settings')),
              closeTo(16, 1),
            );
            expect(find.bySemanticsLabel(RegExp('Error')), findsOneWidget);
            expect(controller.testsSent, 0);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
