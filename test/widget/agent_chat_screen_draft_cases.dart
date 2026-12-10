// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';

import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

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
  AcpSessionManager manager,
) {
  final ssh = _MockSshService();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  final launchPreferences = _MockHostCliLaunchPreferencesService();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final container = ProviderContainer(
    overrides: [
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

Widget _app(ProviderContainer container, {bool showChat = true}) {
  final key = fakeAcpKey();
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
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
