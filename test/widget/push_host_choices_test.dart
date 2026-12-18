import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/push/push_messaging_gateway.dart';
import 'package:monkeyssh/domain/services/push/push_notification_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_components.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_notifications_section.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_selection.dart';
import 'package:monkeyssh/presentation/widgets/push_notification_settings_section.dart';

import '../support/settings_import_test_helpers.dart';

class _ChoicesAuth extends MockAuthStateNotifier {
  void lockForTest() => state = AuthState.locked;
}

class _SavedChoices extends PushNotificationController {
  _SavedChoices(this.db, {required this.blocked});

  final AppDatabase db;
  final bool blocked;

  @override
  PushNotificationState build() => PushNotificationState(
    available: true,
    loaded: true,
    enabled: true,
    registeredHostIds: const {1},
    // Leave disabledHostIds empty as on a failed startup read. The
    // watched row for the second host is already off.
    failure: blocked ? PushSetupFailure.permissionDenied : null,
  );

  @override
  Future<PushTestResult> sendTestWithResult() async =>
      const PushTestResult(PushTestOutcome.sent, hostId: 1);

  void reconcile({required Set<int> disabled, bool busy = false}) {
    state = state.copyWith(disabledHostIds: disabled, busy: busy);
  }

  @override
  Future<void> setHostEnabled(int hostId, {required bool enabled}) async {
    await (db.update(db.hosts)..where((h) => h.id.equals(hostId))).write(
      HostsCompanion(pushWhenClosed: Value(enabled)),
    );
    final disabled = {...state.disabledHostIds};
    enabled ? disabled.remove(hostId) : disabled.add(hostId);
    state = state.copyWith(disabledHostIds: disabled);
  }
}

Future<AppDatabase> _pump(
  WidgetTester tester,
  Widget body, {
  bool blocked = false,
}) async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  for (final label in ['OpenClaw', 'Plain shell']) {
    await db
        .into(db.hosts)
        .insert(
          HostsCompanion.insert(
            label: label,
            hostname: 'dev.example',
            username: 'dev',
            pushWhenClosed: Value(label == 'OpenClaw'),
          ),
        );
  }
  // This agent supports workspaces but has session discovery disabled.
  await AgentLaunchPresetService(SettingsService(db)).setPresetForHost(
    1,
    const AgentLaunchPreset(
      tool: AgentLaunchTool.openclaw,
      tmuxSessionName: 'work',
      remoteMuxBackend: RemoteMuxBackend.monkeyMux,
    ),
  );
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(320, 810);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        authServiceProvider.overrideWithValue(FakeAuthService()),
        authStateProvider.overrideWith(_ChoicesAuth.new),
        pushNotificationsAvailableProvider.overrideWithValue(true),
        pushNotificationControllerProvider.overrideWith(
          () => _SavedChoices(db, blocked: blocked),
        ),
      ],
      child: MaterialApp(
        theme: FluttyTheme.light,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.6)),
            child: Scaffold(body: body),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return db;
}

Finder _choice(int id) => find.byKey(ValueKey('push-settings-host-$id'));

Future<void> _checkChoices(
  WidgetTester tester,
  AppDatabase db, {
  String? offLabel,
}) async {
  void expectOff() {
    final choice = _choice(2);
    expect(tester.widget<SwitchListTile>(choice).value, isFalse);
    expect(
      find.descendant(of: choice, matching: find.textContaining('On ')),
      findsNothing,
    );
    if (offLabel != null) {
      expect(
        find.descendant(of: choice, matching: find.text(offLabel)),
        findsOneWidget,
      );
    }
  }

  expectOff();
  for (final id in [1, 2]) {
    final choice = _choice(id);
    expect(choice, findsOneWidget);
    final tile = tester.widget<SwitchListTile>(choice);
    expect(tile.value, id == 1);
    expect(tile.onChanged, isNotNull);
    await tester.ensureVisible(choice);
    await tester.pumpAndSettle();
    await tester.tap(choice);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(choice).value, id == 2);
    final host = await (db.select(
      db.hosts,
    )..where((h) => h.id.equals(id))).getSingle();
    expect(host.pushWhenClosed, id == 2);
  }
  // External changes arrive independently of the controller. A saved
  // opt-out must take effect without waiting for a new controller value.
  final container = ProviderScope.containerOf(tester.element(_choice(2)));
  final controller = container.read(
    pushNotificationControllerProvider.notifier,
  ) as _SavedChoices;
  Future<void> external(bool value) async {
    await (db.update(db.hosts)..where((h) => h.id.equals(2))).write(
      HostsCompanion(pushWhenClosed: Value(value)),
    );
    await tester.pumpAndSettle();
  }

  await external(false);
  expectOff();
  await external(true);
  expect(tester.widget<SwitchListTile>(_choice(2)).value, isTrue);
  // An outstanding controller opt-out is also respected until reconciled.
  controller.reconcile(disabled: {2}, busy: true);
  await tester.pumpAndSettle();
  expectOff();
  expect(tester.widget<SwitchListTile>(_choice(2)).onChanged, isNull);
  controller.reconcile(disabled: {});
  await tester.pumpAndSettle();
  final recovered = tester.widget<SwitchListTile>(_choice(2));
  expect(recovered.value, isTrue);
  expect(recovered.onChanged, isNotNull);
  await tester.ensureVisible(_choice(2));
  await tester.pumpAndSettle();
  await tester.tap(_choice(2));
  await tester.pumpAndSettle();
  expectOff();
  expect(tester.takeException(), isNull);
}

void main() {
  for (final embedded in [false, true]) {
    testWidgets(
      'saved host choices survive ${embedded ? "onboarding placement" : "standalone placement"}',
      (tester) async {
        final section = PushNotificationSettingsSection(embedded: embedded);
        final db = await _pump(
          tester,
          ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (embedded) SettingsGroupCard(children: [section]) else section,
            ],
          ),
          blocked: embedded,
        );
        await _checkChoices(tester, db, offLabel: embedded ? null : 'Off');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }

  for (final (target, label) in [
    (SettingsControl.push, 'Notify me when the app is closed'),
    (SettingsControl.sendTest, 'Send test notification'),
    (SettingsControl.hostAlerts, 'alerts by host'),
  ]) {
    testWidgets('notification search focuses $label without activating it', (
      tester,
    ) async {
      await _pump(
        tester,
        SettingsSelection(
          target: target,
          child: const NotificationsSettingsBody(),
        ),
      );
      final anchor = find.byKey(ValueKey(target));
      expect(anchor, findsOneWidget);
      final selected = find.descendant(of: anchor, matching: find.text(label));
      expect(selected, findsOneWidget);
      // Search focuses the anchor around the row. The switch and the
      // send button have their own inner focus nodes.
      final focus = tester.binding.focusManager.primaryFocus;
      expect(focus, isNotNull);
      expect(
        find.descendant(
          of: anchor,
          matching: find.byElementPredicate(
            (element) => element == focus!.context,
          ),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .getRect(selected)
            .overlaps(tester.getRect(find.byType(Scaffold))),
        isTrue,
      );
      expect(find.text('Sending test notification…'), findsNothing);
      expect(find.text('Mute this host'), findsNothing);
      expect(find.byType(PushNotificationSettingsSection), findsOneWidget);
    });
  }

  testWidgets(
    'grouped iOS status tracks saved rows before the controller catches up',
    (tester) async {
      final db = await _pump(
        tester,
        const SettingsSelection(
          target: SettingsControl.hostAlerts,
          child: NotificationsSettingsBody(),
        ),
      );
      expect(find.text('Device registered'), findsOneWidget);
      await (db.update(db.hosts)..where((h) => h.id.equals(1))).write(
        const HostsCompanion(pushWhenClosed: Value(false)),
      );
      await tester.pumpAndSettle();
      expect(find.text('No hosts selected'), findsOneWidget);
      expect(find.text('Device registered'), findsNothing);
      await (db.update(db.hosts)..where((h) => h.id.equals(2))).write(
        const HostsCompanion(pushWhenClosed: Value(true)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Waiting for a workspace'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'grouped Android test identifies the verified host until app lock',
    (tester) async {
      await _pump(
        tester,
        const SettingsSelection(
          target: SettingsControl.sendTest,
          child: NotificationsSettingsBody(),
        ),
      );
      final send = find.byKey(const ValueKey('push-settings-test'));
      await tester.tap(send.hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Via OpenClaw'), findsOneWidget);
      expect(find.text('Via Plain shell'), findsNothing);
      final scope = ProviderScope.containerOf(tester.element(send));
      (scope.read(authStateProvider.notifier) as _ChoicesAuth).lockForTest();
      await tester.pumpAndSettle();
      expect(find.text('Via OpenClaw'), findsNothing);
      expect(find.textContaining('Test accepted'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  for (final blocked in [false, true]) {
    testWidgets(
      'full Settings has one editable choice per host (blocked=$blocked)',
      (tester) async {
        final db = await _pump(
          tester,
          const NotificationsSettingsBody(),
          blocked: blocked,
        );
        final background = find.byType(PushNotificationSettingsSection);
        await tester.scrollUntilVisible(background, 200);
        await tester.pumpAndSettle();
        expect(background, findsOneWidget);
        // Inspect the embedded section while mounted, before expanding
        // either host scrolls it off screen.
        for (final id in [1, 2]) {
          expect(
            find.descendant(of: background, matching: _choice(id)),
            findsNothing,
          );
        }
        for (final (id, label) in [(1, 'OpenClaw'), (2, 'Plain shell')]) {
          final title = find.text(label);
          await tester.scrollUntilVisible(title, 200);
          await tester.pumpAndSettle();
          await tester.tap(title.hitTestable());
          await tester.pumpAndSettle();
          final host = find.byKey(ValueKey(id));
          final customize = find.descendant(
            of: host,
            matching: find.text('Customize'),
          );
          await tester.ensureVisible(customize);
          await tester.pumpAndSettle();
          await tester.tap(customize.hitTestable());
          await tester.pumpAndSettle();
          expect(
            find.descendant(of: host, matching: _choice(id)),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: _choice(id),
              matching: find.textContaining('Blocked by iOS'),
            ),
            blocked ? findsOneWidget : findsNothing,
          );
        }
        await _checkChoices(
          tester,
          db,
          offLabel: blocked
              ? 'Saved choice · Blocked by iOS'
              : 'Push off for this host',
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  }
}
