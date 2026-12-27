import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/desktop_update_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_system_sections.dart';

void main() {
  late SettingsService settings;
  late DateTime now;
  late int checks;
  late Future<DesktopUpdateResult> Function() run;
  DesktopUpdateService create() {
    final service = DesktopUpdateService(
      settings,
      now: () => now,
      checkRelease: () async {
        checks++;
        return run();
      },
    );
    addTearDown(service.dispose);
    return service;
  }

  setUp(() {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    settings = SettingsService(db);
    now = DateTime.utc(2026, 12, 26);
    checks = 0;
    run = () async =>
        (status: DesktopUpdateStatus.current, version: '1.0.0', install: null);
  });

  test(
    'checks daily across launches, respects opt-out, and allows a manual check',
    () async {
      await create().check();
      expect(checks, 1);
      now = now.add(const Duration(hours: 23));
      final next = create();
      await next.check();
      expect(checks, 1);
      now = now.add(const Duration(hours: 1));
      await next.check();
      expect(checks, 2);
      await next.setAutomatic(false);
      now = now.add(const Duration(days: 2));
      final disabled = create();
      await disabled.check();
      expect(disabled.automatic, isFalse);
      expect(checks, 2);
      await disabled.check(manual: true);
      expect(checks, 3);
      expect(disabled.status, DesktopUpdateStatus.current);
    },
  );

  test('a failed check can retry and a pending Windows install is never started twice', () async {
    final service = create();
    run = () async => throw const FormatException('bad signature');
    await service.check();
    expect(service.status, DesktopUpdateStatus.failed);
    expect(service.message, isNot(contains('bad signature')));
    final pending = Completer<DesktopUpdateResult>();
    run = () => pending.future;
    final first = service.check();
    await service.check(manual: true);
    pending.complete((
      status: DesktopUpdateStatus.windows,
      version: '1.2.0',
      install: null,
    ));
    await first;
    await service.check(manual: true);
    expect(checks, 2);
    expect(service.message, contains('all windows close'));
  });

  test(
    'a staged direct Mac update waits for quit without a second download',
    () async {
      run = () async =>
          (status: DesktopUpdateStatus.macos, version: '1.2.0', install: null);
      final service = create();
      await service.check();
      await service.check(manual: true);
      expect(checks, 1);
      expect(service.message, contains('quit the app'));
    },
  );

  testWidgets('automatic download waits for an explicit Debian install', (
    tester,
  ) async {
    final service = create();
    var installs = 0;
    final done = Completer<void>();
    run = () async => (
      status: DesktopUpdateStatus.debian,
      version: '1.1.0',
      install: () {
        installs++;
        return done.future;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DesktopUpdateSettings(service: service)),
      ),
    );
    await service.check();
    await tester.pumpAndSettle();
    expect(find.text('Install update'), findsOneWidget);
    expect(find.textContaining('1.1.0'), findsOneWidget);
    expect(installs, 0);
    await tester.tap(find.text('Install update'));
    await tester.pump();
    expect(installs, 1);
    expect(find.textContaining('Installing MonkeySSH'), findsOneWidget);
    done.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Reopen the app'), findsOneWidget);
    expect(find.text('Install update'), findsNothing);
  });

  testWidgets('manual checks work with automatic updates disabled', (
    tester,
  ) async {
    final service = create();
    await service.check();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: DesktopUpdateSettings(service: service)),
      ),
    );
    await tester.tap(find.text('Automatic updates'));
    await tester.pumpAndSettle();
    expect(service.automatic, isFalse);
    await tester.tap(find.text('Check for updates'));
    await tester.pumpAndSettle();
    expect(checks, 2);
    expect(find.text('MonkeySSH is up to date.'), findsOneWidget);
  });
}
