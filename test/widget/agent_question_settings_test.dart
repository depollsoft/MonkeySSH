import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/agent_notification_privacy.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/settings/agent_question_settings.dart';
import 'package:monkeyssh/presentation/screens/settings/settings_notifications_section.dart';
import 'package:monkeyssh/presentation/widgets/acp_elicitation_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_permission_surface.dart';
import 'package:notification_privacy/notification_privacy.dart';

class _NoPin extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.notConfigured;
}

class _Auth extends AuthService {
  @override
  Future<bool> isAuthEnabled() async => false;
}

const _evidence = String.fromEnvironment('AGENT_NOTIFICATION_EVIDENCE');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_evidence.isNotEmpty) {
    setUpAll(() async {
      for (final (family, path) in [
        ('Inter', 'assets/fonts/Inter.ttf'),
        ('JetBrains Mono', 'assets/fonts/JetBrainsMono.ttf'),
        ('MaterialIcons', 'fonts/MaterialIcons-Regular.otf'),
      ]) {
        await (FontLoader(family)..addFont(rootBundle.load(path))).load();
      }
      FluttyTheme.debugUseSystemFonts = false;
    });
  }
  for (final os in [TargetPlatform.android, TargetPlatform.iOS]) {
    test(
      'a locked edit rotates just its host on recovery after restart on $os',
      () async {
        debugDefaultTargetPlatformOverride = os;
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        const original = AgentAlertOptions(
          epoch: 'aaaaaaaa-2222-4333-8444-555555555555',
          quickReply: true,
        );
        var stored = original.encoded;
        var locked = true;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              ..setMockMethodCallHandler(notificationPrivacyChannel, (
                call,
              ) async {
                if (locked) throw PlatformException(code: 'locked');
                if (call.method == 'write') stored = call.arguments as String;
                return call.method == 'read' ? stored : true;
              });
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
          messenger.setMockMethodCallHandler(notificationPrivacyChannel, null);
        });
        ProviderContainer open() => ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        final container = open();
        final privacy = container.read(agentAlertOptionsProvider.notifier);
        var changed = false;
        await privacy.changeEnrollment(7, () async => changed = true);
        expect(changed, isTrue);
        expect((await privacy.read(7)).previews, isFalse);
        expect(stored == original.encoded, isTrue);
        container.dispose();
        locked = false;
        final reopened = open();
        addTearDown(reopened.dispose);
        final restored = reopened.read(agentAlertOptionsProvider.notifier);
        await restored.refresh();
        final rotated = await restored.read(7);
        expect(rotated.previews, isTrue);
        expect(rotated.epoch == original.epoch, isFalse);
        expect((await restored.read(8)).encoded == original.encoded, isTrue);
        expect(
          await SettingsService(db)
              .getString(SettingKeys.pushPreviewHostResets),
          isNull,
        );
      },
    );
  }

  test(
    'PIN setup invalidates a pending read even if storage later fails',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final deferred = Completer<AgentAlertOptions>();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          agentAlertReaderProvider.overrideWithValue(() => deferred.future),
        ],
      );
      addTearDown(container.dispose);
      final privacy = container.read(agentAlertOptionsProvider.notifier);
      final choice = privacy.read();
      final revision = privacy.revision;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(
              notificationPrivacyChannel,
              (_) async => false,
            );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          notificationPrivacyChannel,
          null,
        ),
      );
      final auth = container.read(authServiceProvider);
      final setup = auth.setupPin('123456');
      expect(auth.configuringPin, isTrue);
      expect(privacy.revision, isNot(revision));
      deferred.complete(
        const AgentAlertOptions(epoch: 'old', quickReply: true),
      );
      expect((await choice).previews, isFalse);
      await expectLater(setup, throwsStateError);
      expect(auth.configuringPin, isFalse);
    },
  );

  testWidgets('question rows adapt to the pane and align their footer', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(960, 1000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (final width in [640.0, 320.0]) {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            authStateProvider.overrideWith(_NoPin.new),
            authServiceProvider.overrideWithValue(_Auth()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: const NotificationsSettingsBody(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final key in ['agent-question-preview', 'agent-quick-reply']) {
        final tile = tester.widget<SwitchListTile>(find.byKey(ValueKey(key)));
        expect(tile.secondary, width == 320 ? isNull : isNotNull);
        expect(tile.value, isFalse);
      }
      final heading = tester.getTopLeft(find.text('agent questions'));
      final footer = tester.getTopLeft(
        find.textContaining('Review permissions in the app.'),
      );
      expect(heading.dx, 20);
      expect(footer.dx, heading.dx);
    }
  });

  for (final dark in [false, true]) {
    testWidgets('private default and explicit choices, dark = $dark', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = SettingsService(db);
      await tester.runAsync(settings.preload);
      addTearDown(db.close);
      final boundary = GlobalKey();
      String? stored;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(notificationPrivacyChannel, (
              call,
            ) async {
              if (call.method == 'read') return stored;
              stored = call.method == 'disable'
                  ? null
                  : call.arguments as String;
              return true;
            });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          notificationPrivacyChannel,
          null,
        ),
      );
      Future<void> capture(String name) async {
        if (_evidence.isEmpty) return;
        await tester.runAsync(() async {
          final box =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await box.toImage(pixelRatio: 2);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$_evidence/$name-${dark ? 'dark-large' : 'light'}.png')
              .writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      Future<void> show(String title, Widget child) async {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              settingsServiceProvider.overrideWithValue(settings),
              authStateProvider.overrideWith(_NoPin.new),
              authServiceProvider.overrideWithValue(_Auth()),
            ],
            child: RepaintBoundary(
              key: boundary,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: dark ? FluttyTheme.dark : FluttyTheme.light,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(dark ? 1.3 : 1)),
                  child: child!,
                ),
                home: Scaffold(
                  appBar: AppBar(title: Text(title)),
                  body: SafeArea(
                    child: ListView(
                      padding: const EdgeInsets.all(16),
                      children: [child],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await show('Notifications', const AgentQuestionSettings());
      expect(stored, isNull);
      await capture('01-private');
      await tester.tap(find.text('Preview questions'));
      await tester.pumpAndSettle();
      expect(stored, isNull);
      expect(find.textContaining('private project details'), findsOneWidget);
      expect(find.textContaining('notification history'), findsOneWidget);
      await capture('02-disclosure');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(stored, isNull);
      await tester.tap(find.text('Preview questions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show questions'));
      await tester.pumpAndSettle();
      expect(AgentAlertOptions.decode(stored).previews, isTrue);
      expect(AgentAlertOptions.decode(stored).quickReply, isFalse);
      expect(
        find.text('Which environment should I deploy to?'),
        findsOneWidget,
      );
      await capture('03-preview-only');
      await tester.tap(find.text('Quick replies'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Never send secrets'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(AgentAlertOptions.decode(stored).previews, isTrue);
      expect(AgentAlertOptions.decode(stored).quickReply, isFalse);
      await tester.tap(find.text('Quick replies'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Allow quick replies'));
      await tester.pumpAndSettle();
      expect(AgentAlertOptions.decode(stored).quickReply, isTrue);
      await capture('03-question-preview');
      await tester.tap(find.text('Preview questions'));
      await tester.pumpAndSettle();
      expect(stored, isNull);

      final prompt = acpToolPromptFromSession(
        AcpPendingPermission(
          requestKey: 'r',
          sessionId: 's',
          toolCallId: 't',
          title: 'reading this file',
          subject: 'lib/features/calendar.dart',
          fullSubject: '/workspace/atlas/lib/features/calendar.dart',
          requestedAt: DateTime(2026),
          options: const [
            AcpPermissionOption(
              id: 'a',
              name: 'Allow once',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
            AcpPermissionOption(
              id: 'd',
              name: 'Deny',
              kind: AcpPermissionOptionKind.rejectOnce,
            ),
          ],
        ),
        onSelect: (_) async {},
        onCancel: () async {},
        locationLine: 'Demo host · /workspace/atlas',
      );
      await show(
        'Codex',
        AcpPermissionSurface(prompts: [prompt], reviewKey: prompt.stableKey),
      );
      expect(
        find.text('/workspace/atlas/lib/features/calendar.dart'),
        findsOneWidget,
      );
      expect(
        find.text('Allow once applies only to this request.'),
        findsOneWidget,
      );
      await capture('04-unlocked-permission');
      final question = AcpElicitationRequest.parse(
        const {
          'sessionId': 's',
          'mode': 'form',
          'message': 'Which color should I use?',
          'requestedSchema': {
            'type': 'object',
            'properties': {
              'answer': {'type': 'string'},
            },
            'required': ['answer'],
          },
        },
        formSupported: true,
        urlSupported: false,
      );
      await show(
        'Codex',
        AcpElicitationSurface(
          agentLabel: 'Codex',
          elicitations: [
            AcpSessionElicitation(
              requestKey: 'q',
              request: question,
              requestedAt: DateTime(2026),
            ),
          ],
          awaiting: const [],
          onAccept: (_, _) async {},
          onDecline: (_) async {},
          onCancel: (_) async {},
          onOpenUrl: (_) async => false,
          onDismissAwaiting: (_) {},
        ),
      );
      await capture('05-unlocked-question');
      await show(
        'Codex',
        AcpPermissionSurface(
          reviewKey: 'write-2',
          prompts: [
            for (final index in [1, 2])
              AcpWritePermissionPrompt(
                stableKey: 'write-$index',
                fileName: 'config.json',
                fullPath: '/workspace/atlas/module-$index/config.json',
                locationLine: 'Demo host · /workspace/atlas',
                contentBytes: 18,
                onApprove: () async {},
                onReject: () async {},
                revealContent: () => 'hidden until requested',
              ),
          ],
        ),
      );
      expect(
        find.text('/workspace/atlas/module-2/config.json'),
        findsOneWidget,
      );
      expect(
        find.text('/workspace/atlas/module-1/config.json'),
        findsOneWidget,
      );
      expect(find.text('Demo host · /workspace/atlas'), findsOneWidget);
      expect(find.text('hidden until requested'), findsNothing);
      await capture('06-unlocked-write');
    });
  }
}
