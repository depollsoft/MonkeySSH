import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_components.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_selection.dart';
import 'package:monkeyssh/presentation/screens/settings_screen.dart';
import 'package:monkeyssh/presentation/widgets/adaptive_button_row.dart';
import 'package:monkeyssh/presentation/widgets/push_notification_settings_section.dart';

import '../../helpers/permission_channel_test_helper.dart';
import '../../support/settings_import_test_helpers.dart'
    show FakeAuthService, MockAuthStateNotifier;

class _FakeController extends PushNotificationController {
  _FakeController(this.initial);

  final PushNotificationState initial;
  final calls = <String>[];
  PushTestOutcome testOutcome = PushTestOutcome.sent;
  Completer<void>? testGate;

  @override
  PushNotificationState build() => initial;

  @override
  Future<PushSetupFailure?> enable() async {
    calls.add('enable');
    state = state.copyWith(enabled: true);
    return null;
  }

  @override
  Future<void> recheckPermission() async {
    calls.add('recheckPermission');
    state = state.copyWith(clearFailure: true);
  }

  @override
  Future<void> disable() async {
    calls.add('disable');
    state = state.copyWith(enabled: false);
  }

  @override
  Future<void> setHostEnabled(int hostId, {required bool enabled}) async {
    calls.add('host:$hostId:$enabled');
    final disabled = {...state.disabledHostIds};
    enabled ? disabled.remove(hostId) : disabled.add(hostId);
    state = state.copyWith(disabledHostIds: disabled);
  }

  @override
  Future<PushTestOutcome> sendTest() async {
    calls.add('test');
    await testGate?.future;
    return testOutcome;
  }
}

Host _host(int id, String label) => Host(
  id: id,
  label: label,
  hostname: '$label.example.com',
  port: 22,
  username: 'root',
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: false,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
);

Future<_FakeController> _pump(
  WidgetTester tester, {
  required bool available,
  bool embedded = false,
  bool inSettings = false,
  double textScale = 1,
  ThemeData? theme,
  PushNotificationState state = const PushNotificationState(
    available: true,
    loaded: true,
  ),
}) async {
  final controller = _FakeController(state);
  final db = inSettings
      ? AppDatabase.forTesting(NativeDatabase.memory())
      : null;
  if (db != null) addTearDown(db.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (db != null) ...[
          databaseProvider.overrideWithValue(db),
          authServiceProvider.overrideWithValue(FakeAuthService()),
          authStateProvider.overrideWith(MockAuthStateNotifier.new),
        ],
        pushNotificationsAvailableProvider.overrideWithValue(available),
        pushNotificationControllerProvider.overrideWith(() => controller),
        allHostsProvider.overrideWith(
          (ref) => Stream.value([_host(1, 'build-box'), _host(2, 'gpu-rig')]),
        ),
      ],
      child: MaterialApp(
        theme: theme ?? ThemeData.dark(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: inSettings
                ? const SettingsScreen(
                    initialCategory: SettingsCategory.notifications,
                  )
                : Scaffold(
                    body: ListView(
                      padding: embedded
                          ? const EdgeInsets.all(16)
                          : EdgeInsets.zero,
                      children: [
                        PushNotificationSettingsSection(embedded: embedded),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

/// Registers tests from push_notification_settings_section_test.dart.
void registerPresentationWidgetsPushNotificationSettingsSectionTests() {
  group('push_notification_settings_section', () {
    for (final enabled in [false, true]) {
      testWidgets(
        'Settings search reveals the test action or its prerequisite without sending (enabled=$enabled)',
        (tester) async {
          tester.view
            ..devicePixelRatio = 1
            ..physicalSize = const Size(390, 650);
          addTearDown(tester.view.reset);
          final controller = await _pump(
            tester,
            available: true,
            inSettings: true,
            state: PushNotificationState(
              available: true,
              loaded: true,
              enabled: enabled,
            ),
          );
          final search = find.byKey(const ValueKey('settings-search-field'));
          await tester.enterText(search, 'send test notification');
          await tester.pumpAndSettle();
          await tester.tap(find.text('Send test notification'));
          await tester.pumpAndSettle();
          final anchor = find.byKey(const ValueKey(SettingsControl.sendTest));
          final target = find.byKey(
            ValueKey(enabled ? 'push-settings-test' : 'push-settings-enabled'),
          );
          expect(find.descendant(of: anchor, matching: target), findsOneWidget);
          expect(
            target.hitTestable(),
            findsOneWidget,
            reason: 'Control bounds ${tester.getRect(target)}',
          );
          expect(controller.calls, isEmpty);
        },
      );
    }

    testWidgets(
      'a narrow Settings detail pane keeps blocked push recovery separate from editable saved choices',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(720, 910);
        addTearDown(tester.view.reset);
        final controller = await _pump(
          tester,
          available: true,
          inSettings: true,
          theme: FluttyTheme.fromTerminalTheme(
            TerminalThemes.tokyoNightNight,
            brightness: Brightness.dark,
          ),
          textScale: 1.4,
          state: const PushNotificationState(
            available: true,
            loaded: true,
            enabled: true,
            registeredHostIds: {1},
            failure: PushSetupFailure.permissionDenied,
          ),
        );
        final hub = find.byKey(SettingsCategory.notifications.hubKey);
        expect(tester.widget<SettingsHubTile>(hub).selected, isTrue);
        expect(
          tester.widget<SettingsHubTile>(hub).summaryMaxLines,
          greaterThan(1),
        );
        final summary = tester.widget<Text>(
          find.descendant(
            of: hub,
            matching: find.textContaining('Push blocked'),
          ),
        );
        final colors = Theme.of(tester.element(hub)).colorScheme;
        expect(
          contrastRatio(summary.style!.color!, colors.primaryContainer),
          greaterThanOrEqualTo(4.5),
        );
        final header = find.text('saved choices');
        expect(
          find.ancestor(
            of: header,
            matching: find.byType(SettingsSectionHeader),
          ),
          findsOneWidget,
        );
        expect(
          find.ancestor(of: header, matching: find.byType(SettingsGroupCard)),
          findsOneWidget,
        );
        final actions = find.byType(AdaptiveButtonRow);
        expect(
          find.descendant(of: actions, matching: find.byType(FilledButton)),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(find.text('Check again')).dy,
          greaterThan(tester.getBottomLeft(find.text('Open Settings')).dy),
        );
        final first = find.byKey(const ValueKey('push-settings-host-1'));
        await tester.ensureVisible(first);
        await tester.pumpAndSettle();
        expect(
          tester.widget<Text>(find.text('build-box')).style?.fontFamily,
          'Inter',
        );
        await tester.tap(first);
        await tester.pumpAndSettle();
        expect(controller.calls, ['host:1:false']);
        expect(tester.widget<SwitchListTile>(first).value, isFalse);
        expect(find.text('Blocked by iOS'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('builds without push support render nothing', (tester) async {
      await _pump(tester, available: false);
      expect(find.text('Notify me when the app is closed'), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
    });

    testWidgets('the opt-in switch starts off and turns push on', (
      tester,
    ) async {
      final controller = await _pump(tester, available: true);
      final optIn = find.byKey(const ValueKey('push-settings-enabled'));
      expect(tester.widget<SwitchListTile>(optIn).value, isFalse);
      expect(find.textContaining('Prompts, output, paths'), findsOneWidget);
      expect(find.byKey(const ValueKey('push-settings-test')), findsNothing);

      await tester.tap(optIn);
      await tester.pumpAndSettle();

      expect(controller.calls, ['enable']);
      expect(tester.widget<SwitchListTile>(optIn).value, isTrue);
      expect(find.text('build-box'), findsOneWidget);
      expect(find.byKey(const ValueKey('push-settings-test')), findsOneWidget);
    });

    testWidgets('the switch is disabled until settings load', (tester) async {
      await _pump(
        tester,
        available: true,
        state: const PushNotificationState(available: true),
      );
      final optIn = find.byKey(const ValueKey('push-settings-enabled'));
      expect(tester.widget<SwitchListTile>(optIn).onChanged, isNull);
    });

    testWidgets('the switch is disabled while busy', (tester) async {
      await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          busy: true,
        ),
      );
      final optIn = find.byKey(const ValueKey('push-settings-enabled'));
      expect(tester.widget<SwitchListTile>(optIn).onChanged, isNull);
      expect(find.text('Updating…'), findsOneWidget);
    });

    testWidgets('a failed opt-in explains itself with text and an icon', (
      tester,
    ) async {
      await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          failure: PushSetupFailure.permissionDenied,
        ),
      );
      expect(
        find.textContaining('Allow them in system settings'),
        findsOneWidget,
      );
      final icon = tester.widget<Icon>(find.byIcon(Icons.error_outline));
      expect(icon.semanticLabel, 'Error');
    });

    for (final enabled in [false, true]) {
      testWidgets(
        'iOS permission recovery preserves opt-in (enabled=$enabled)',
        (tester) async {
          final calls = answerPermissionChannel((_) async => true);
          final controller = await _pump(
            tester,
            available: true,
            state: PushNotificationState(
              available: true,
              loaded: true,
              enabled: enabled,
              failure: PushSetupFailure.permissionDenied,
            ),
          );
          expect(calls, isEmpty);
          expect(
            find.widgetWithText(FilledButton, 'Open Settings'),
            findsOneWidget,
          );
          final heading = find.text('Blocked by iOS');
          expect(
            tester.getTopLeft(heading).dy,
            lessThan(
              tester
                  .getTopLeft(
                    find.byKey(const ValueKey('push-settings-enabled')),
                  )
                  .dy,
            ),
          );
          if (enabled) {
            expect(find.text('saved choices'), findsOneWidget);
            expect(find.textContaining('workspace to register'), findsNothing);
            expect(
              find.textContaining('Registered with this host'),
              findsNothing,
            );
            expect(
              find.widgetWithText(TextButton, 'Check again'),
              findsOneWidget,
            );
            final testTile = find.byKey(const ValueKey('push-settings-test'));
            expect(tester.widget<ListTile>(testTile).enabled, isFalse);
          }
          await tester.tap(find.text('Open Settings'));
          await tester.pumpAndSettle();
          expect(calls.map((call) => call.method), ['openAppSettings']);
          expect(controller.calls, isEmpty);
          final tile = find.byKey(const ValueKey('push-settings-enabled'));
          expect(tester.widget<SwitchListTile>(tile).value, enabled);
          if (enabled) {
            await tester.tap(find.text('Check again'));
            await tester.pumpAndSettle();
            expect(controller.calls, ['recheckPermission']);
            expect(find.text('Open Settings'), findsNothing);
            expect(find.text('saved choices'), findsNothing);
            expect(find.text('Waiting for a workspace'), findsOneWidget);
            final testTile = find.byKey(const ValueKey('push-settings-test'));
            expect(tester.widget<ListTile>(testTile).enabled, isTrue);
          } else {
            await tester.tap(find.text('Check again'));
            await tester.pumpAndSettle();
            expect(controller.calls, ['recheckPermission']);
            expect(find.text('Push is off'), findsOneWidget);
            expect(tester.widget<SwitchListTile>(tile).value, isFalse);
          }
        },
        variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      );
    }

    testWidgets(
      'blocked iOS on narrow screens keeps saved switches and keyboard focus',
      (tester) async {
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(320, 810);
        addTearDown(tester.view.reset);
        final calls = answerPermissionChannel((_) async => false);
        final controller = await _pump(
          tester,
          available: true,
          textScale: 1.6,
          embedded: true,
          theme: FluttyTheme.light,
          state: const PushNotificationState(
            available: true,
            loaded: true,
            enabled: true,
            registeredHostIds: {1},
            disabledHostIds: {2},
            failure: PushSetupFailure.permissionDenied,
          ),
        );
        expect(tester.takeException(), isNull);
        for (final id in [1, 2]) {
          final host = find.byKey(ValueKey('push-settings-host-$id'));
          expect(tester.widget<SwitchListTile>(host).value, id == 1);
        }
        expect(find.textContaining('Registered with this host'), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(calls.single.method, 'openAppSettings');
        expect(find.textContaining('Couldn’t open Settings'), findsOneWidget);
        expect(controller.calls, isEmpty);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'blocked status and both controls are accessible in dark mode',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          await _pump(
            tester,
            available: true,
            theme: FluttyTheme.dark,
            state: const PushNotificationState(
              available: true,
              loaded: true,
              enabled: true,
              failure: PushSetupFailure.permissionDenied,
            ),
          );
          await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
          await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
          await expectLater(tester, meetsGuideline(textContrastGuideline));
        } finally {
          semantics.dispose();
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets('an enabled device explains which step is retrying', (
      tester,
    ) async {
      await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          enabled: true,
          loaded: true,
          failure: PushSetupFailure.appCheckFailed,
        ),
      );
      expect(find.textContaining('could not verify'), findsOneWidget);
      expect(find.textContaining('retry automatically'), findsOneWidget);
      expect(find.text('Open Settings'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('hosts can be turned off one by one', (tester) async {
      final controller = await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          enabled: true,
          disabledHostIds: {2},
          registeredHostIds: {1},
        ),
      );
      expect(find.text('Device registered'), findsOneWidget);
      final first = find.byKey(const ValueKey('push-settings-host-1'));
      final second = find.byKey(const ValueKey('push-settings-host-2'));
      expect(tester.widget<SwitchListTile>(first).value, isTrue);
      expect(tester.widget<SwitchListTile>(second).value, isFalse);
      // State is spelled out, not only shown by the switch.
      expect(
        find.descendant(of: second, matching: find.text('Off')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: first,
          matching: find.text('Registered with this host’s workspace'),
        ),
        findsOneWidget,
      );

      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(controller.calls, ['host:1:false']);
      expect(find.text('No hosts selected'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(first).value, isFalse);
    });

    testWidgets('send test notification reports the outcome', (tester) async {
      final controller = await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          enabled: true,
        ),
      );
      controller.testOutcome = PushTestOutcome.noConnectedHost;
      await tester.tap(find.byKey(const ValueKey('push-settings-test')));
      await tester.pumpAndSettle();

      expect(controller.calls, ['test']);
      expect(
        find.text(pushTestOutcomeMessage(PushTestOutcome.noConnectedHost)),
        findsOneWidget,
      );
    });

    testWidgets('send test cannot be tapped again while one is on its way', (
      tester,
    ) async {
      final controller = await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          enabled: true,
        ),
      );
      controller.testGate = Completer<void>();
      final tile = find.byKey(const ValueKey('push-settings-test'));
      await tester.tap(tile);
      await tester.pump();
      expect(tester.widget<ListTile>(tile).enabled, isFalse);
      await tester.tap(tile, warnIfMissed: false);
      expect(controller.calls, ['test']);
      controller.testGate!.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(tile).enabled, isTrue);
    });

    testWidgets('targets are large enough and labelled', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(
        tester,
        available: true,
        state: const PushNotificationState(
          available: true,
          loaded: true,
          enabled: true,
        ),
      );
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      semantics.dispose();
    });

    test('host status says when a host has not registered yet', () {
      const state = PushNotificationState(
        enabled: true,
        disabledHostIds: {3},
        registeredHostIds: {1, 3},
      );
      expect(pushHostStatus(state, 1), 'Registered with this host’s workspace');
      expect(
        pushHostStatus(state, 2),
        'Open a MonkeyMux workspace to register',
      );
      expect(pushHostStatus(state, 3), 'Off');
    });

    test('every outcome and failure has a message', () {
      for (final outcome in PushTestOutcome.values) {
        expect(pushTestOutcomeMessage(outcome), isNotEmpty);
      }
      for (final failure in PushSetupFailure.values) {
        expect(pushSetupFailureMessage(failure), isNotEmpty);
      }
    });
  });
}
