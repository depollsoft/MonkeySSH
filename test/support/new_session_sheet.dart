import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_worktree_launcher.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/widgets/acp_new_session_sheet.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import 'fake_acp_session_manager.dart';
import 'memory_settings_service.dart';

/// Connects to nothing: every attempt ends with [result].
class ConnectingActiveSessions extends ActiveSessionsNotifier {
  /// Creates sessions whose attempts end with [result].
  ConnectingActiveSessions({
    this.result = const SshConnectionResult(success: true, connectionId: 1),
  });

  /// How each connection attempt ends.
  final SshConnectionResult result;

  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{};

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    if (!result.success) {
      reportConnectionAttemptError(hostId, result.error ?? 'Connection failed');
    }
    return result;
  }
}

/// Opens the new-session sheet for host 1 with the button "open" of [app],
/// or of an app that preselects [initialProviderId].
Future<void> openNewSessionSheet(
  WidgetTester tester,
  FakeAcpSessionManager manager, {
  Widget? app,
  String initialProviderId = AcpBuiltinProviderIds.claudeAgent,
  String initialWorkingDirectory = '~/src/app',
  Host? host,
  List<AcpProvider>? providers,
  SettingsService? settings,
  bool startInYoloMode = false,
  AgentLaunchPreset? preset,
  Error? presetError,
  AgentWorktreeLauncher? worktreeLauncher,
  SshSession? activeSession,
  SshConnectionResult connectionResult = const SshConnectionResult(
    success: true,
    connectionId: 1,
  ),
  List<Override> overrides = const [],
}) async {
  final ssh = MockSshService();
  when(() => ssh.allSessions).thenReturn([?activeSession]);
  when(() => ssh.getSessionsForHost(any())).thenReturn([?activeSession]);
  when(() => ssh.getSession(any())).thenReturn(activeSession);
  final presets = MockAgentLaunchPresetService();
  when(presets.getAllPresets).thenAnswer((_) async {
    if (presetError != null) throw presetError;
    return {1: ?preset};
  });
  final launchPreferences = MockHostCliLaunchPreferencesService();
  when(() => launchPreferences.getPreferencesForHost(any())).thenAnswer(
    (_) async => HostCliLaunchPreferences(startInYoloMode: startInYoloMode),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        acpSessionManagerProvider.overrideWithValue(manager),
        settingsServiceProvider.overrideWithValue(
          settings ?? MemorySettingsService(),
        ),
        activeSessionsProvider.overrideWith(
          () => ConnectingActiveSessions(result: connectionResult),
        ),
        sshServiceProvider.overrideWithValue(ssh),
        agentLaunchPresetServiceProvider.overrideWithValue(presets),
        hostCliLaunchPreferencesServiceProvider.overrideWithValue(
          launchPreferences,
        ),
        allHostsProvider.overrideWith(
          (ref) => Stream.value([host ?? testHost()]),
        ),
        acpProvidersProvider.overrideWith(
          (ref) => Stream.value(providers ?? acpBuiltinProviders),
        ),
        if (worktreeLauncher != null)
          agentWorktreeLauncherProvider.overrideWithValue(worktreeLauncher),
        ...overrides,
      ],
      child:
          app ??
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showAcpNewSessionSheet(
                    context,
                    initialHostId: 1,
                    initialProviderId: initialProviderId,
                    initialWorkingDirectory: initialWorkingDirectory,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}
