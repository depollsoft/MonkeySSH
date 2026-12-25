import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcut_scope.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';

import '../helpers/mocks.dart';
import 'fake_acp_session_manager.dart';

/// An app that shows the chat of [fakeAcpKey] in [manager].
///
/// The host has default settings, and an SSH connection only when [connected].
/// [media] replaces the window's own MediaQuery unless it is null.
Widget agentChatApp(
  FakeAcpSessionManager manager, {
  bool connected = false,
  MediaQueryData? media = const MediaQueryData(size: Size(390, 800)),
  ThemeData? theme,
  bool appShortcuts = false,
  bool embedded = false,
  AcpChatActionsController? chatActions,
  AcpComposerFocusController? composerFocusController,
  List<Override> overrides = const [],
}) {
  final ssh = MockSshService();
  final session = MockSshSession();
  when(() => session.connectionId).thenReturn(7);
  when(() => session.remoteIsWindows).thenReturn(false);
  when(() => ssh.getSessionsForHost(any()))
      .thenReturn([if (connected) session]);
  final launchPreferences = MockHostCliLaunchPreferencesService();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final key = fakeAcpKey();
  final chat = AgentChatScreen(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
    attachmentActionsBuilder: (_, _) => const AcpComposerAttachmentActions(),
    embedded: embedded,
    connectOnMount: false,
    chatActions: chatActions,
    composerFocusController: composerFocusController,
  );
  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostAgentFeaturesProvider.overrideWith(
        (_, _) => Stream.value(const HostAgentFeatures()),
      ),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
      ...overrides,
    ],
    child: MaterialApp(
      theme: theme,
      builder: appShortcuts
          ? (context, child) => AppShortcutsHost(child: child!)
          : null,
      home: media == null ? chat : MediaQuery(data: media, child: chat),
    ),
  );
}
