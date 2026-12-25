// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/auth_lifecycle_controller.dart';
import 'package:monkeyssh/app/incoming_share_bridge.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/incoming_share.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/incoming_share.dart';

import '../helpers/test_fixtures.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _NoBridges extends ConnectionBridgeMetadataNotifier {
  @override
  HostBridgeMetadata build() => HostBridgeMetadata.empty;
}

class _MockSshService extends Mock implements SshService {}

class _MockHostCliLaunchPreferencesService extends Mock
    implements HostCliLaunchPreferencesService {}

class _PromptRecordingManager extends FakeAcpSessionManager {
  _PromptRecordingManager({super.sessions});

  final List<List<AcpContentBlock>> prompts = <List<AcpContentBlock>>[];

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    prompts.add(List<AcpContentBlock>.of(content));
    return const AcpPromptResult(stopReason: AcpStopReason.endTurn);
  }
}

ProviderContainer _container(
  SettingsService settings,
  AcpSessionManager manager, {
  TestAuthStateNotifier? auth,
  DateTime Function()? now,
}) {
  final ssh = _MockSshService();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  final launchPreferences = _MockHostCliLaunchPreferencesService();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final container = ProviderContainer(
    overrides: [
      if (now != null) dateTimeNowProvider.overrideWithValue(now),
      if (auth != null) ...[
        authStateProvider.overrideWith(() => auth),
        allHostsProvider.overrideWith((_) => Stream.value([testHost()])),
        connectionBridgeMetadataProvider.overrideWith(_NoBridges.new),
      ],
      settingsServiceProvider.overrideWithValue(settings),
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostAgentFeaturesProvider.overrideWith(
        (_, _) => Stream.value(const HostAgentFeatures()),
      ),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Widget _app(
  ProviderContainer container, {
  bool showChat = true,
  bool shares = false,
}) {
  final key = fakeAcpKey();
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      navigatorKey: shares ? appNavigatorKey : null,
      builder: shares ? (_, child) => IncomingShareBridge(child: child!) : null,
      home: showChat
          ? AgentChatScreen(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              connectOnMount: false,
              attachmentActionsBuilder: (_, _) =>
                  const AcpComposerAttachmentActions(),
            )
          : const SizedBox(),
    ),
  );
}

Iterable<String> _savedDraftKeys(MemorySettingsService settings) =>
    settings.values.keys.where(SettingKeys.isAcpComposerDraft);

/// Registers tests from agent_chat_screen_draft_test.dart.
void registerWidgetAgentChatScreenDraftTests() {
  group('agent_chat_screen_draft', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    for (final prefix in ['!', '!!']) {
      testWidgets('a $prefix command draft keeps the incoming share pending', (
        tester,
      ) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [fakeAcpSession(title: 'Target chat')],
        );
        addTearDown(manager.dispose);
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        final shared = '${prefix}date';
        var pulls = 0;
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => ++pulls == 1 ? {'text': shared} : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(
          _app(
            _container(MemorySettingsService(), manager, auth: auth),
            shares: true,
          ),
        );
        await tester.pumpAndSettle();
        final pending = '${prefix}pending';
        await tester.enterText(find.byType(TextField), pending);
        auth.current = AuthState.unlocked;
        await tester.pumpAndSettle();
        await tester.tap(find.text('Target chat').last);
        await tester.pumpAndSettle();

        final composer = tester
            .widget<AcpComposer>(find.byType(AcpComposer))
            .controller;
        final add = find.widgetWithText(TextButton, 'Add to draft');
        expect(composer.text, pending);
        expect(composer.isShellCommandMode, isTrue);
        expect(add, findsNothing);
        expect(find.text('Change destination').hitTestable(), findsOneWidget);
        expect(find.text('Finish the current command first.'), findsOneWidget);
        expect(
          tester
              .widget<IncomingShareScope>(find.byType(IncomingShareScope))
              .item
              ?.text,
          shared,
        );
        expect(pulls, 1);
        expect(manager.prompts, isEmpty);

        await tester.enterText(find.byType(TextField), '');
        await tester.pumpAndSettle();
        expect(find.text('Change destination'), findsNothing);
        expect(add.hitTestable(), findsOneWidget);
        await tester.tap(add);
        await tester.pumpAndSettle();
        expect(composer.isShellCommandMode, isFalse);
        expect(composer.text, 'Shared text\n$shared');
        expect(manager.prompts, isEmpty);
        await tester.tap(find.bySemanticsLabel('Send'));
        await tester.pumpAndSettle();
        expect(
          (manager.prompts.single.single as AcpTextContent).text,
          'Shared text\n$shared',
        );
        expect(pulls, 2);
      });
    }

    testWidgets(
      'cold and warm shares wait for unlock, append once and never auto-send',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [
            fakeAcpSession(
              title: 'Target agent',
              capabilities: const AcpAgentCapabilities(
                prompt: AcpPromptCapabilities(image: true),
              ),
            ),
          ],
        );
        addTearDown(manager.dispose);
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        final shares = <Map<String, Object>>[
          {
            'name': 'shot.png',
            'bytes': Uint8List.fromList([1, 2, 3]),
            'text': 'Look here',
          },
        ];
        var pulls = 0;
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'take');
          pulls++;
          return shares.isEmpty ? null : shares.removeAt(0);
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(
          _app(
            _container(MemorySettingsService(), manager, auth: auth),
            shares: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(pulls, 0);
        expect(find.text('shot.png'), findsNothing);
        final composer =
            tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
              ..setText('Keep me  ');
        auth.current = AuthState.unlocked;
        await tester.pumpAndSettle();
        expect(find.text('shot.png'), findsOneWidget);
        await tester.tap(find.text('Target agent').last);
        await tester.pumpAndSettle();
        expect(composer.attachments, isEmpty);
        tester.view
          ..devicePixelRatio = 1
          ..physicalSize = const Size(344, 760)
          ..viewInsets = const FakeViewPadding(bottom: 290);
        addTearDown(tester.view.reset);
        tester.platformDispatcher.textScaleFactorTestValue = 1.45;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pumpAndSettle();
        final bar = tester.getRect(
          find.byKey(const ValueKey('acp-share-surface')),
        );
        final dock = tester.getRect(
          find.byKey(const ValueKey('acp-composer-surface')),
        );
        expect(bar.left, dock.left);
        expect(bar.right, dock.right);
        expect(bar.bottom, lessThanOrEqualTo(dock.top));
        expect(dock.bottom, lessThanOrEqualTo(470));
        await tester.tap(find.text('Add to draft'));
        await tester.pumpAndSettle();
        expect(composer.attachments.single.candidate.name, 'shot.png');
        tester.view.reset();
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        await tester.pumpAndSettle();
        expect(composer.text, 'Keep me  \n\nLook here');
        expect(manager.prompts, isEmpty);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        shares.add({'text': 'https://example.org'});
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Target agent').last);
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Discard share'));
        await tester.pumpAndSettle();
        expect(composer.text, 'Keep me  \n\nLook here');
        expect(composer.attachments, hasLength(1));
        expect(manager.prompts, isEmpty);

        shares.add({'text': 'Another detail'});
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('available'),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Target agent').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add to draft'));
        await tester.pumpAndSettle();
        expect(composer.text, 'Keep me  \n\nLook here\n\nAnother detail');
        expect(manager.prompts, isEmpty);
        await tester.tap(find.bySemanticsLabel('Send'));
        await tester.pumpAndSettle();
        expect(manager.prompts.single.last, isA<AcpImageContent>());
      },
    );

    testWidgets(
      'locking removes only the share picker and unlock starts a fresh choice',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager();
        addTearDown(manager.dispose);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        var pulls = 0;
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => switch (++pulls) {
            1 => {'text': 'pending link'},
            2 => {'text': 'next item'},
            _ => null,
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

        // Deliberately keep the root navigator alive across auth changes.
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: _container(MemorySettingsService(), manager, auth: auth),
            child: MaterialApp(
              navigatorKey: appNavigatorKey,
              builder: (_, child) => IncomingShareBridge(child: child!),
              home: Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () => auth.current = AuthState.unlocked,
                    child: const Text('Unlock'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Unlock'));
        await tester.pumpAndSettle();
        expect(find.text('pending link'), findsOneWidget);
        await tester.tap(find.text('Review in terminal…'));
        await tester.pumpAndSettle();
        expect(find.text('terminal host'), findsOneWidget);

        // A route above the share sheet must survive its removal.
        unawaited(
          showDialog<void>(
            context: appNavigatorKey.currentContext!,
            builder: (context) => AlertDialog(
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Dismiss other dialog'),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        auth.lockForAutoLock();
        await tester.pumpAndSettle();
        expect(find.text('pending link'), findsNothing);
        expect(find.byType(BottomSheet, skipOffstage: false), findsNothing);
        await tester.tap(find.text('Dismiss other dialog'));
        await tester.pumpAndSettle();
        expect(appNavigatorKey.currentState!.canPop(), isFalse);
        expect(find.text('Unlock').hitTestable(), findsOneWidget);

        await tester.tap(find.text('Unlock'));
        await tester.pumpAndSettle();
        expect(pulls, 1);
        expect(find.text('pending link'), findsOneWidget);
        expect(find.text('agent drafts'), findsOneWidget);
        expect(find.text('terminal host'), findsNothing);

        // The selection may already be returning as auth changes. Unlock
        // before the push future resumes to exercise the stale result guard.
        appNavigatorKey.currentState!.pop(ShareDestination.agent(fakeAcpKey()));
        auth
          ..lockForAutoLock()
          ..current = AuthState.unlocked;
        await tester.pumpAndSettle();
        expect(pulls, 1);
        expect(find.text('pending link'), findsOneWidget);
        expect(find.byType(BottomSheet, skipOffstage: false), findsOneWidget);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(find.text('next item'), findsOneWidget);
        expect(find.text('pending link'), findsNothing);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        auth.lockForAutoLock();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Unlock'));
        await tester.pumpAndSettle();
        expect(appNavigatorKey.currentState!.canPop(), isFalse);
        expect(manager.prompts, isEmpty);
      },
    );

    testWidgets(
      'share review is revoked on lock and on expiry across suspension',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [fakeAcpSession(title: 'Review target')],
        );
        addTearDown(manager.dispose);
        var now = DateTime(2026);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        var pulls = 0;
        messenger.setMockMethodCallHandler(
          channel,
          (_) async =>
              ++pulls == 1 ? {'text': 'share', 'remainingMs': 60000} : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          _app(
            _container(
              MemorySettingsService(),
              manager,
              auth: auth,
              now: () => now,
            ),
            shares: true,
          ),
        );
        for (final label in ['Review shared text', 'Upload shared file?']) {
          auth.current = AuthState.unlocked;
          await tester.pumpAndSettle();
          await tester.tap(find.text('Review target').last);
          await tester.pumpAndSettle();
          final context = tester.element(find.byType(AcpComposer));
          final share = tester.widget<IncomingShareScope>(
            find.byType(IncomingShareScope),
          );
          final result = share.confirm(
            context,
            (_) => AlertDialog(title: Text(label)),
          );
          await tester.pumpAndSettle();
          expect(find.text(label), findsOneWidget);
          if (label == 'Review shared text') {
            auth.lockForAutoLock();
          } else {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.inactive,
            );
            now = now.add(const Duration(minutes: 2));
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          }
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          expect(await result, isFalse);
          expect(share.finish(), isFalse);
          // A late terminal-mode lookup cannot present a revoked review.
          expect(
            await share.confirm(context, (_) => const AlertDialog()),
            isFalse,
          );
          expect(appNavigatorKey.currentState!.canPop(), isFalse);
        }
        expect(pulls, 2);
        expect(manager.prompts, isEmpty);
      },
    );

    testWidgets(
      'replacing the owning page releases the next share without a pop',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [fakeAcpSession(title: 'Active agent')],
        );
        addTearDown(manager.dispose);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        final shares = ['one', 'two'];
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => shares.isEmpty ? null : {'text': shares.removeAt(0)},
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          _app(
            _container(MemorySettingsService(), manager, auth: auth),
            shares: true,
          ),
        );
        auth.current = AuthState.unlocked;
        await tester.pumpAndSettle();
        await tester.tap(find.text('Active agent').last);
        await tester.pumpAndSettle();
        expect(find.text('Add to draft'), findsOneWidget);
        unawaited(
          appNavigatorKey.currentState!.pushReplacement<void, void>(
            MaterialPageRoute(builder: (_) => const Scaffold()),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('two'), findsOneWidget);
        expect(manager.prompts, isEmpty);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'leaving an embedded destination reoffers the same share without a route pop',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [fakeAcpSession(title: 'Embedded agent')],
        );
        addTearDown(manager.dispose);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        var pulls = 0;
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => switch (++pulls) {
            1 => {'text': 'first item'},
            2 => {'text': 'second item'},
            _ => null,
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final visible = ValueNotifier(true);
        addTearDown(visible.dispose);
        final key = fakeAcpKey();
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: _container(MemorySettingsService(), manager, auth: auth),
            child: MaterialApp(
              navigatorKey: appNavigatorKey,
              builder: (_, child) => IncomingShareBridge(child: child!),
              home: Scaffold(
                body: ValueListenableBuilder(
                  valueListenable: visible,
                  builder: (_, showing, _) => showing
                      ? AgentChatScreen(
                          hostId: key.hostId,
                          providerId: key.providerId,
                          bridgeId: key.bridgeId,
                          acpSessionId: key.acpSessionId,
                          connectOnMount: false,
                          embedded: true,
                          onExitEmbedded: () => visible.value = false,
                          attachmentActionsBuilder: (_, _) =>
                              const AcpComposerAttachmentActions(),
                        )
                      : const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        auth.current = AuthState.unlocked;
        await tester.pumpAndSettle();
        await tester.tap(find.text('Embedded agent').last);
        await tester.pumpAndSettle();
        expect(find.text('Add to draft'), findsOneWidget);
        tester
            .widget<AgentChatScreen>(find.byType(AgentChatScreen))
            .onExitEmbedded!();
        await tester.pumpAndSettle();
        expect(pulls, 1);
        expect(find.text('first item'), findsOneWidget);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(find.text('second item'), findsOneWidget);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
        expect(manager.prompts, isEmpty);
      },
    );

    testWidgets(
      'Back in an already open chat discards the share and releases the next one',
      (tester) async {
        final auth = TestAuthStateNotifier(AuthState.locked);
        final manager = _PromptRecordingManager(
          sessions: [fakeAcpSession(title: 'Current agent')],
        );
        addTearDown(manager.dispose);
        const channel = MethodChannel(
          'xyz.depollsoft.monkeyssh/incoming_share',
        );
        final messenger = tester.binding.defaultBinaryMessenger;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        final shares = ['discard this', 'next share'];
        messenger.setMockMethodCallHandler(
          channel,
          (_) async => shares.isEmpty ? null : {'text': shares.removeAt(0)},
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await tester.pumpWidget(
          _app(
            _container(MemorySettingsService(), manager, auth: auth),
            shares: true,
            showChat: false,
          ),
        );
        final key = fakeAcpKey();
        unawaited(
          appNavigatorKey.currentState!.push<void>(
            MaterialPageRoute(
              builder: (_) => AgentChatScreen(
                hostId: key.hostId,
                providerId: key.providerId,
                bridgeId: key.bridgeId,
                acpSessionId: key.acpSessionId,
                connectOnMount: false,
                attachmentActionsBuilder: (_, _) =>
                    const AcpComposerAttachmentActions(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        auth.current = AuthState.unlocked;
        await tester.pumpAndSettle();
        expect(find.text('discard this'), findsOneWidget);
        await tester.tap(find.text('Current agent').last);
        await tester.pumpAndSettle();
        expect(find.text('Add to draft'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('discard this'), findsNothing);
        expect(find.text('next share'), findsOneWidget);
        expect(manager.prompts, isEmpty);
        await tester.tap(find.text('Discard'));
        await tester.pumpAndSettle();
      },
    );

    testWidgets('a draft typed before the OS evicts the app comes back on the '
        'next launch, unsent until Send is tapped', (tester) async {
      final settings = MemorySettingsService();
      final firstRun = _PromptRecordingManager(sessions: [fakeAcpSession()]);
      addTearDown(firstRun.dispose);
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );

      await tester.pumpWidget(_app(_container(settings, firstRun)));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField),
        'Check why the deploy failed',
      );
      // Switching to another app saves at once; no typing pause is needed.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();

      // Eviction: nothing else runs, not even dispose. The next launch sees
      // only what was on disk at this moment.
      final disk = MemorySettingsService(Map.of(settings.values));
      expect(_savedDraftKeys(disk), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final nextRun = _PromptRecordingManager(sessions: [fakeAcpSession()]);
      addTearDown(nextRun.dispose);
      await tester.pumpWidget(_app(_container(disk, nextRun)));
      await tester.pumpAndSettle();

      expect(find.text('Check why the deploy failed'), findsOneWidget);
      expect(find.text('unsent draft restored'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(firstRun.prompts, isEmpty);
      expect(nextRun.prompts, isEmpty);

      await tester.tap(find.bySemanticsLabel('Send'));
      await tester.pumpAndSettle();

      expect(nextRun.prompts, hasLength(1));
      final text = nextRun.prompts.single.single as AcpTextContent;
      expect(text.text, 'Check why the deploy failed');
      expect(_savedDraftKeys(disk), isEmpty);
      expect(find.text('unsent draft restored'), findsNothing);
    });

    testWidgets('a pasted screenshot lost to eviction is reported, not '
        'silently dropped', (tester) async {
      final settings = MemorySettingsService();
      final firstRun = _PromptRecordingManager(sessions: [fakeAcpSession()]);
      addTearDown(firstRun.dispose);
      final focus = AcpComposerFocusController();
      final key = fakeAcpKey();
      final container = _container(settings, firstRun);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: AgentChatScreen(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              connectOnMount: false,
              composerFocusController: focus,
              attachmentActionsBuilder: (_, _) =>
                  const AcpComposerAttachmentActions(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      focus.pasteImage(Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47]));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      final disk = MemorySettingsService(Map.of(settings.values));
      await tester.pumpWidget(const SizedBox());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

      final nextRun = _PromptRecordingManager(sessions: [fakeAcpSession()]);
      addTearDown(nextRun.dispose);
      await tester.pumpWidget(_app(_container(disk, nextRun)));
      await tester.pumpAndSettle();

      // The draft was only the screenshot, so nothing of it came back.
      expect(find.text('unsent draft not restored'), findsOneWidget);
      expect(
        find.textContaining('Pasted image.png couldn’t be restored'),
        findsOne,
      );
      expect(nextRun.prompts, isEmpty);
    });

    testWidgets('deleting the session deletes its saved draft', (tester) async {
      final settings = MemorySettingsService();
      final manager = _PromptRecordingManager(
        sessions: [fakeAcpSession(capabilities: fakeAcpForkCapabilities())],
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(_app(_container(settings, manager)));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Never mind');
      await tester.pump(const Duration(seconds: 1));
      expect(_savedDraftKeys(settings), hasLength(1));

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete session'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete session'));
      await tester.pumpAndSettle();

      expect(manager.deleted, hasLength(1));
      expect(_savedDraftKeys(settings), isEmpty);
    });

    testWidgets('switching away and back in the same run keeps the draft '
        'without the restored banner', (tester) async {
      final settings = MemorySettingsService();
      final manager = _PromptRecordingManager(sessions: [fakeAcpSession()]);
      addTearDown(manager.dispose);
      final container = _container(settings, manager);

      await tester.pumpWidget(_app(container));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Half a thought');
      await tester.pump();

      await tester.pumpWidget(_app(container, showChat: false));
      await tester.pumpWidget(_app(container));
      await tester.pumpAndSettle();

      expect(find.text('Half a thought'), findsOneWidget);
      expect(find.text('unsent draft restored'), findsNothing);
      expect(manager.prompts, isEmpty);
    });
  });
}
