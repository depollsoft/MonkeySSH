import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/rendering.dart';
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
  List<String> labels = const ['OpenClaw', 'Plain shell'],
}) async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  for (final label in labels) {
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
  group('with many hosts', () {
    final labels = [for (var i = 1; i <= 200; i++) 'Host $i'];
    int built() =>
        find.byType(ExpansionTile, skipOffstage: false).evaluate().length;
    Future<void> show(WidgetTester tester, String text, double step) async {
      await tester.scrollUntilVisible(
        find.text(text),
        step,
        scrollable: find.byType(Scrollable).first,
        maxScrolls: 200,
      );
      await tester.pumpAndSettle();
    }

    testWidgets('builds only the hosts near the screen', (tester) async {
      final db = await _pump(
        tester,
        const NotificationsSettingsBody(),
        labels: labels,
      );
      expect(built(), inInclusiveRange(1, 30));
      await show(tester, 'Host 200', 2000);
      expect(built(), inInclusiveRange(1, 30));
      await (db.update(db.hosts)..where((h) => h.id.equals(200))).write(
        const HostsCompanion(label: Value('Renamed')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
    });

    testWidgets('an open host is as it was after scrolling away', (
      tester,
    ) async {
      final db = await _pump(
        tester,
        const NotificationsSettingsBody(),
        labels: labels,
      );
      await show(tester, 'Host 1', 100);
      await tester.tap(find.text('Host 1'));
      await tester.pumpAndSettle();
      await show(tester, 'Host 100', 600);
      expect(find.text('Off'), findsNothing);
      await show(tester, 'Off', -500);
      await tester.ensureVisible(find.text('Off'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Off'));
      await tester.pumpAndSettle();
      expect(find.text('Undo'), findsOneWidget);

      await show(tester, 'Host 150', 600);
      expect(find.text('Undo'), findsNothing);
      // Another host moves to the top, so the open one moves down a place.
      await (db.update(db.hosts)..where((h) => h.id.equals(200))).write(
        const HostsCompanion(sortOrder: Value(-1)),
      );
      await tester.pumpAndSettle();
      await show(tester, 'Undo', -500);
      await tester.ensureVisible(find.text('Undo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      final host = await (db.select(
        db.hosts,
      )..where((h) => h.id.equals(1))).getSingle();
      expect(host.notifyAgentAttention, isTrue);
    });

    testWidgets('a host closed during its Undo is let go off screen', (
      tester,
    ) async {
      await _pump(tester, const NotificationsSettingsBody(), labels: labels);
      await show(tester, 'Host 1', 100);
      await tester.tap(find.text('Host 1'));
      await tester.pumpAndSettle();
      await show(tester, 'Off', 50);
      await tester.tap(find.text('Off'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Undo'));
      await tester.pumpAndSettle();
      final title = find.ancestor(
        of: find.text('Host 1', skipOffstage: false),
        matching: find.byType(ListTile, skipOffstage: false),
      );
      await tester.tap(find.text('Undo'));
      tester.widget<ListTile>(title.first).onTap!();
      await tester.pumpAndSettle();
      expect(find.text('Undo', skipOffstage: false), findsNothing);

      await show(tester, 'Host 100', 600);
      expect(find.text('Host 1', skipOffstage: false), findsNothing);
    });

    testWidgets('a save that fails off screen is reported', (tester) async {
      final db = await _pump(
        tester,
        const NotificationsSettingsBody(),
        labels: labels,
      );
      await show(tester, 'Host 1', 100);
      await tester.tap(find.text('Host 1'));
      await tester.pumpAndSettle();
      await show(tester, 'Off', 50);
      final title = find.ancestor(
        of: find.text('Host 1', skipOffstage: false),
        matching: find.byType(ListTile, skipOffstage: false),
      );
      // Holds the save back, and makes it fail once it gets its turn.
      final busy = Completer<void>();
      final other = db.transaction(() async {
        await db.customStatement(
          'CREATE TRIGGER refuse BEFORE UPDATE ON hosts '
          "BEGIN SELECT RAISE(ABORT, 'refused'); END",
        );
        await busy.future;
      });
      await tester.tap(find.text('Off'));
      tester.widget<ListTile>(title.first).onTap!();
      await tester.pumpAndSettle();
      await show(tester, 'Host 100', 600);
      expect(find.text('Host 1', skipOffstage: false), findsOneWidget);

      busy.complete();
      await other;
      await tester.pumpAndSettle();
      expect(
        find.text('Could not save alert settings for Host 1. Try again.'),
        findsOneWidget,
      );
      await show(tester, 'Host 150', 600);
      expect(find.text('Host 1', skipOffstage: false), findsNothing);
    });

    testWidgets('search shows the first hosts under their header', (
      tester,
    ) async {
      await _pump(
        tester,
        const SettingsSelection(
          target: SettingsControl.hostAlerts,
          child: NotificationsSettingsBody(),
        ),
        labels: labels,
      );
      final header = tester.getRect(find.text('alerts by host'));
      expect(header.top, inInclusiveRange(0, 810 * .4));
      expect(
        tester.getTopLeft(find.text('Host 1')).dy,
        greaterThan(header.bottom),
      );
      expect(built(), inInclusiveRange(1, 30));
    });

    for (final target in [null, SettingsControl.hostAlerts]) {
      testWidgets('a screen reader hears where it is in the list '
          '(${target == null ? "menu" : "search"})', (tester) async {
        final semantics = tester.ensureSemantics();
        await _pump(
          tester,
          SettingsSelection(
            target: target,
            child: const NotificationsSettingsBody(),
          ),
          labels: labels,
        );
        SemanticsData list() => find.semantics
            .byPredicate(
              (node) => node.getSemanticsData().scrollChildCount != null,
            )
            .evaluate()
            .single
            .getSemanticsData();
        // Two headers, the in-session alerts and the background push.
        const groups = 4;
        expect(list().scrollChildCount, groups + labels.length);
        await show(tester, 'in-session alerts', -200);
        await tester.drag(find.byType(Scrollable).first, const Offset(0, 500));
        await tester.pumpAndSettle();
        expect(list().scrollIndex, 0);
        await show(tester, 'Host 100', 600);
        expect(list().scrollIndex, inInclusiveRange(groups + 80, groups + 100));
        semantics.dispose();
      });
    }
  });

  testWidgets('a long card looks the same as a short one', (tester) async {
    List<Widget> rows(int count) => [
      for (var i = 0; i < count; i++)
        ListTile(
          key: ValueKey(i),
          title: Text('Row $i'),
          tileColor: Colors.amber,
          onTap: () {},
        ),
    ];
    Future<List<int>> look(Widget sliver) async {
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.light,
          home: RepaintBoundary(
            key: key,
            child: Scaffold(
              body: CustomScrollView(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
                    sliver: sliver,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      return (await tester.runAsync(() async {
        final image =
            await (key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage();
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!.buffer.asUint8List();
      }))!;
    }

    for (final count in [1, 2, 5, 40]) {
      final short = await look(
        SliverToBoxAdapter(child: SettingsGroupCard(children: rows(count))),
      );
      final long = await look(SliverSettingsGroupCard(children: rows(count)));
      expect(long, short, reason: '$count rows');
    }
  });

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
