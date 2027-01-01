// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_background_work.dart';
import 'package:monkeyssh/domain/models/acp_composer_draft.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_native_preview.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/acp_usage_limit.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/agent_usage.dart';
import 'package:monkeyssh/domain/models/git_working_tree.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_composer_draft_store.dart';
import 'package:monkeyssh/domain/services/acp_concurrency_policy.dart';
import 'package:monkeyssh/domain/services/acp_handoff_service.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_side_chat.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/git_working_tree_service.dart';
import 'package:monkeyssh/domain/services/hidden_agent_tools.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_history.dart';
import 'package:monkeyssh/presentation/controllers/acp_open_chats.dart';
import 'package:monkeyssh/presentation/controllers/acp_unread_tracker.dart';
import 'package:monkeyssh/presentation/controllers/system_keyboard_visibility_controller.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_request_focus.dart';
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_agent_work_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_auth_method_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_chat_typography.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_connection_support.dart';
import 'package:monkeyssh/presentation/widgets/acp_elicitation_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_floating_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_terminal.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_tool_ticker.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_permission_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';
import 'package:monkeyssh/presentation/widgets/acp_subagent_row.dart';
import 'package:monkeyssh/presentation/widgets/acp_subagent_window.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_export_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_transcript_search_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_usage.dart';
import 'package:monkeyssh/presentation/widgets/acp_user_prompt.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';
import 'package:monkeyssh/presentation/widgets/image_viewer_screen.dart';
import 'package:monkeyssh/presentation/widgets/scroll_edge_fade.dart';
import 'package:monkeyssh/presentation/widgets/system_bottom_inset.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';
import 'package:monkeyssh/presentation/widgets/terminal_pinch_zoom_gesture_handler.dart';
import 'package:monkeyssh/presentation/widgets/zoomable_image_viewer.dart';

import '../helpers/acp_test_fakes.dart' show FakeAcpTransport;
import '../helpers/distant_sftp.dart';
import '../helpers/in_memory_sftp.dart';
import '../helpers/keyboard_visibility_channel.dart';
import '../helpers/mocks.dart';
import '../helpers/prompt_rail.dart';
import '../helpers/slow_sftp_server.dart';
import '../helpers/tap_selectable_text.dart';
import '../helpers/test_png.dart';
import '../helpers/test_slice.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/fake_git_working_tree_service.dart';
import '../support/fake_history_host.dart';
import '../support/generated_chat.dart';
import '../support/memory_settings_service.dart';

class _FakeSftpClient extends Fake implements SftpClient {}

class _SideChatManager extends FakeAcpSessionManager {
  _SideChatManager(AcpSessionState source)
    : super(sessions: [source], isProUnlocked: true);

  bool sideClosed = false;
  bool rejectProviders = false;
  final agent = FakeAcpTransport(
    sessionIdPrefix: 'side-',
    autoReplyPrompt: true,
    onRequest: (agent, id, method, params) {
      if (method == 'session/prompt') {
        agent.notify('session/update', {
          'sessionId': 'side-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'A separate answer'},
          },
        });
      }
      return false;
    },
  );

  @override
  AcpSideChat createSideChat(AcpSessionKey key) => AcpSideChat(
    currentSource: () => state.byKeyValue(key.value),
    onClose: () => sideClosed = true,
    applyProviders: (_) async => rejectProviders ? 1 : 0,
    connect: (_) async => AcpClient(AcpJsonRpcConnection(transport: agent)),
  );
}

class _RetryProviderSignInManager extends FakeAcpSessionManager {
  _RetryProviderSignInManager({
    required AcpSessionState initialSession,
    required this.finalSession,
  }) : super(sessions: [initialSession]);

  final AcpSessionState finalSession;

  @override
  Future<AcpSessionLaunchResult> retrySetup(
    AcpSessionKey key, {
    AcpAuthenticationChooser? chooseAuthentication,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    retriedSetups.add(key);
    if (retriedSetups.length == 1 && chooseAuthentication != null) {
      await chooseAuthentication(
        AcpAuthenticationRequest(
          hostId: key.hostId,
          providerId: key.providerId,
          providerLabel: 'Copilot CLI',
          methods: const [AcpAuthMethod(id: 'oauth', name: 'Browser login')],
          authenticate: (method, {cancellation, onBrowserLaunch}) async => null,
        ),
      );
      return AcpSessionLaunchFailed(
        key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.authenticationRequired,
          message: 'Sign in required.',
        ),
      );
    }
    setupFailures.remove(key.value);
    emit(AcpSessionManagerState(sessions: [finalSession]));
    onSessionPublished?.call(finalSession.key);
    return AcpSessionLaunchStarted(finalSession.key);
  }
}

class _SubagentStopManager extends FakeAcpSessionManager {
  _SubagentStopManager({super.sessions});

  final stoppedSubagents = <String>[];

  @override
  Future<void> cancelSubagent(AcpSessionKey key, String childSessionId) async =>
      stoppedSubagents.add(childSessionId);
}

class _ChildWorkspaceManager extends FakeAcpSessionManager {
  _ChildWorkspaceManager(List<AcpSessionState> sessions)
    : super(sessions: sessions);

  @override
  String? childWorkingDirectory(AcpSessionKey key, String child) =>
      child == 'nested' ? '/work/child' : null;
}

class _SteeringChatManager extends FakeAcpSessionManager {
  _SteeringChatManager(
    AcpSessionState session,
    this.outcome, {
    this.stillQueued = true,
    this.queueOnPrompt = true,
  }) : super(sessions: [session]);

  final AcpSteeringOutcome? outcome;
  final bool stillQueued;
  final bool queueOnPrompt;
  final steered = <(AcpSessionKey, String, int?)>[];

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    sentPrompts.add(List<AcpContentBlock>.of(content));
    sentPromptKeys.add(key);
    final timeline = AcpTimelineBuilder();
    final id = timeline.appendLocalUserPrompt(content, queued: queueOnPrompt);
    final session = state.byKeyValue(key.value)!;
    emit(
      AcpSessionManagerState(
        sessions: [session.copyWith(timeline: timeline.snapshot())],
      ),
    );
    onQueued?.call(id);
    return Future.value(
      const AcpPromptResult(stopReason: AcpStopReason.endTurn),
    );
  }

  @override
  Future<AcpSteeringOutcome?> steerQueuedPrompt(
    AcpSessionKey key,
    String localMessageId, {
    int? expectedTurnToken,
  }) async {
    steered.add((key, localMessageId, expectedTurnToken));
    if (!stillQueued) {
      final session = state.byKeyValue(key.value)!;
      emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(timeline: AcpTimelineBuilder().snapshot()),
          ],
        ),
      );
    }
    return outcome;
  }
}

/// A manager whose chat is one that [host] keeps.
class _PagingAcpSessionManager extends FakeAcpSessionManager {
  _PagingAcpSessionManager(this.host, List<AcpSessionState> sessions)
    : super(sessions: sessions);

  final FakeHistoryHost host;
  bool connected = true;

  @override
  bool pagesHistory(AcpSessionKey key) => connected;

  @override
  Future<String> requestHistory(
    AcpSessionKey key,
    Map<String, Object?> request,
  ) => host.request(request);
}

Widget _wrap(
  FakeAcpSessionManager manager, {
  Size size = const Size(390, 800),
  AcpSessionKey? routeKey,
  bool hasActiveSshSession = false,
  bool embedded = false,
  bool showChat = true,
  bool connectOnMount = true,
  double? preferredFontSize,
  String? preferredFontFamily,
  ValueChanged<double>? onFontSizeCommitted,
  AcpChatPreviewChanged? onPreviewChanged,
  AcpChatNativePreviewChanged? onNativePreviewChanged,
  AcpChatScrollState? initialScrollState,
  AcpRequestFocus? initialRequest,
  AcpChatScrollChanged? onScrollChanged,
  ValueChanged<AcpSessionKey>? onSessionChanged,
  void Function(AcpSessionKey from, AcpSessionKey to)? onSessionRekeyed,
  VoidCallback? onExitEmbedded,
  VoidCallback? onEmbeddedSetupRemoved,
  AcpChatActionsController? chatActions,
  VoidCallback? onBlockedBack,
  bool hostsActivityInBottomBar = false,
  SftpClient? sftpClient,
  SshService? sshService,
  AcpChatAttachmentActionsBuilder? attachmentActionsBuilder,
  EdgeInsets mediaPadding = EdgeInsets.zero,
  EdgeInsets mediaViewInsets = EdgeInsets.zero,
  ValueListenable<double>? keyboardInset,
  List<Override> overrides = const [],
  ThemeData? theme,
  GlobalKey<NavigatorState>? navigatorKey,
}) {
  final ssh = MockSshService();
  final launchPreferences = MockHostCliLaunchPreferencesService();
  final key = routeKey ?? fakeAcpKey();
  final sshSession = MockSshSession();
  when(() => sshSession.connectionId).thenReturn(7);
  when(() => sshSession.hostId).thenReturn(key.hostId);
  when(() => sshSession.remoteIsWindows).thenReturn(false);
  when(sshSession.sftp)
      .thenAnswer((_) async => sftpClient ?? _FakeSftpClient());
  when(() => ssh.getSessionsForHost(any())).thenReturn(
    hasActiveSshSession ? <SshSession>[sshSession] : const <SshSession>[],
  );
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  Widget chat = AgentChatScreen(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
    attachmentActionsBuilder:
        attachmentActionsBuilder ??
        (_, _) => const AcpComposerAttachmentActions(),
    embedded: embedded,
    connectOnMount: connectOnMount,
    preferredFontSize: preferredFontSize,
    preferredFontFamily: preferredFontFamily,
    onFontSizeCommitted: onFontSizeCommitted,
    onPreviewChanged: onPreviewChanged,
    onNativePreviewChanged: onNativePreviewChanged,
    initialScrollState: initialScrollState,
    initialRequest: initialRequest,
    onScrollChanged: onScrollChanged,
    onSessionChanged: onSessionChanged,
    onSessionRekeyed: onSessionRekeyed,
    onExitEmbedded: onExitEmbedded,
    onEmbeddedSetupRemoved: onEmbeddedSetupRemoved,
    chatActions: chatActions,
    hostsActivityInBottomBar: hostsActivityInBottomBar,
  );
  // An embedded chat leaves the keyboard to the terminal screen, whose
  // Scaffold shrinks the chat above it.
  if (embedded && keyboardInset != null) chat = Scaffold(body: chat);
  if (onBlockedBack != null) {
    chat = PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) onBlockedBack();
      },
      child: chat,
    );
  }

  Widget media(EdgeInsets viewInsets) => MediaQuery(
    data: MediaQueryData(
      size: size,
      padding: EdgeInsets.fromLTRB(
        mediaPadding.left,
        mediaPadding.top,
        mediaPadding.right,
        (mediaPadding.bottom - viewInsets.bottom).clamp(0, double.infinity),
      ),
      viewPadding: mediaPadding,
      viewInsets: viewInsets,
    ),
    // The app installs this guard above its navigator.
    child: PlatformKeyboardInsetMediaQuery(
      child: showChat ? chat : const Text('Terminal viewport'),
    ),
  );

  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(sshService ?? ssh),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
      hostRepositoryProvider.overrideWithValue(_StubHostRepository()),
      ...overrides,
    ],
    child: MaterialApp(
      navigatorKey: navigatorKey,
      theme: theme,
      home: keyboardInset == null
          ? media(mediaViewInsets)
          : ValueListenableBuilder<double>(
              valueListenable: keyboardInset,
              builder: (_, inset, _) => media(EdgeInsets.only(bottom: inset)),
            ),
    ),
  );
}

/// Pumps the chat for [session] under a router whose SFTP route records the
/// opened location and closes with an error when its button is tapped.
Future<void> _pumpWithSftpRoute(
  WidgetTester tester,
  AcpSessionState session,
  ValueSetter<Uri> onOpen, {
  FakeAcpSessionManager? sessionManager,
}) async {
  FluttyTheme.debugUseSystemFonts = true;
  final manager = sessionManager ?? FakeAcpSessionManager(sessions: [session]);
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) =>
            _wrap(manager, connectOnMount: false, hasActiveSshSession: true),
      ),
      GoRoute(
        path: '/sftp/:hostId',
        builder: (context, state) {
          onOpen(state.uri);
          return Scaffold(
            body: TextButton(
              onPressed: () => context.pop('Could not open in SFTP'),
              child: const Text('SFTP browser'),
            ),
          );
        },
      ),
    ],
  );
  addTearDown(() {
    router.dispose();
    manager.dispose();
    FluttyTheme.debugUseSystemFonts = false;
  });
  await tester.pumpWidget(MaterialApp.router(routerConfig: router));
  await tester.pumpAndSettle();
}

class _StubHostRepository extends Fake implements HostRepository {
  @override
  Stream<HostAgentFeatures> watchAgentFeatures(int hostId) =>
      Stream.value(const HostAgentFeatures());
}

class _FixedHandoffAgents implements AcpHandoffAgents {
  const _FixedHandoffAgents(this.agents);

  final List<AcpHandoffAgent> agents;

  @override
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  }) async => agents;
}

class _PolicyAwareHandoffAgents implements AcpHandoffAgents {
  const _PolicyAwareHandoffAgents({
    required this.yoloAgents,
    required this.askAgents,
  });

  final List<AcpHandoffAgent> yoloAgents;
  final List<AcpHandoffAgent> askAgents;

  @override
  Future<List<AcpHandoffAgent>> list(
    int hostId, {
    required bool startInYoloMode,
  }) async => startInYoloMode ? yoloAgents : askAgents;
}

/// A manager that gates and records session launches started during handoff.
class _HandoffManager extends FakeAcpSessionManager {
  _HandoffManager({super.sessions, this.startStarted, this.startGate});

  final Completer<void>? startStarted;
  final Completer<void>? startGate;

  @override
  Future<AcpSessionLaunchResult> handOffSession(
    AcpSessionKey key, {
    required String providerId,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    AcpSessionWorkspaceOptions? workspace,
    AcpPendingHandoffContext? pendingHandoffContext,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    if (startStarted case final started? when !started.isCompleted) {
      started.complete();
    }
    if (startGate case final gate?) {
      await gate.future;
    }
    return super.handOffSession(
      key,
      providerId: providerId,
      cwd: cwd,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      launchCommandOverride: launchCommandOverride,
      providerLabelOverride: providerLabelOverride,
      autoApprovePermissions: autoApprovePermissions,
      permissionPolicy: permissionPolicy,
      workspace: workspace,
      pendingHandoffContext: pendingHandoffContext,
      onSessionPublished: onSessionPublished,
    );
  }
}

/// Overrides that configure available host agents for model-picker switching.
List<Override> _handoffOverrides(
  FakeAcpSessionManager manager,
  List<AcpHandoffAgent> agents, {
  SettingsService? settings,
  bool handoffEnabled = false,
}) {
  final resolvedSettings = settings ?? MemorySettingsService();
  final service = AcpHandoffService(
    manager: manager,
    agents: _FixedHandoffAgents(agents),
    hiddenToolsForHost: (hostId) async {
      final saved = await resolvedSettings.getJson(
        SettingKeys.hiddenAgentTools,
      );
      final names = saved?[hostId.toString()];
      if (names is! List) return const <AgentLaunchTool>{};
      return names
          .whereType<String>()
          .map(agentLaunchToolFromStorageName)
          .nonNulls
          .toSet();
    },
    isEnabledForHost: (_) => handoffEnabled,
  );
  return [
    settingsServiceProvider.overrideWithValue(resolvedSettings),
    hostAgentFeaturesProvider.overrideWith(
      (_, _) => Stream.value(HostAgentFeatures(agentHandoff: handoffEnabled)),
    ),
    acpHandoffServiceProvider.overrideWithValue(service),
  ];
}

const _handoffAgents = [
  AcpHandoffAgent(
    id: 'copilot',
    providerId: 'builtin:copilot-cli',
    label: 'Copilot CLI',
    command: 'copilot --acp',
  ),
  AcpHandoffAgent(
    id: 'codex',
    providerId: AcpBuiltinProviderIds.codex,
    label: 'Codex',
    command: 'codex-acp',
  ),
  AcpHandoffAgent.unavailable(
    id: 'pi',
    providerId: AcpBuiltinProviderIds.pi,
    label: 'Pi',
    problem: 'Not set up.',
  ),
];

Future<void> _openComposer(WidgetTester tester) async {
  await tester.tap(
    find.descendant(
      of: find.byType(AcpComposer),
      matching: find.byType(TextField),
    ),
  );
  await tester.pumpAndSettle();
}

class _UsageReader extends Fake implements AgentManagementService {
  int reads = 0;
  int writes = 0;
  AgentUsage? cached;
  Completer<AgentResetOutcome>? pendingWrite;
  Completer<AgentUsage?>? pendingRead;
  bool Function()? current;

  @override
  Future<AgentUsage?> readUsageForTool(
    SshSession session,
    AgentLaunchTool tool, {
    bool Function()? shouldContinue,
    bool forceRefresh = false,
  }) async {
    reads++;
    expect(tool, AgentLaunchTool.codex);
    expect(forceRefresh, isTrue);
    current = shouldContinue;
    if (pendingRead != null) return pendingRead!.future;
    if (cached != null) return cached;
    return const AgentUsage(
      status: AgentUsageStatus.available,
      resetKey: 'credit',
      resetCredits: 1,
      windows: [AgentUsageWindow(label: 'Weekly', usedPercent: 100)],
    );
  }

  @override
  Future<AgentResetOutcome> consumeUsageReset(
    SshSession session,
    String usageId,
    String key,
  ) async {
    writes++;
    if (pendingWrite != null) return pendingWrite!.future;
    return AgentResetOutcome.reset;
  }
}

void main() => registerAgentChatScreenTests(slice: 0);

/// Registers one of the three slices of this suite.
void registerAgentChatScreenTests({required int slice}) {
  final tests = TestSlice(slice, count: 3);
  final test = tests.test;
  final testWidgets = tests.testWidgets;

  Future<
    ({
      _UsageReader reader,
      AcpSessionState session,
      AcpSessionState failed,
      void Function(AcpSessionState) emit,
    })
  >
  pumpResetChat(WidgetTester tester, {bool modelPicker = false}) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.codex);
    final session =
        fakeAcpSession(
          key: key,
          providerLabel: 'Codex',
          timeline: fakeAcpTimeline('Started'),
          modelState: modelPicker
              ? const AcpModelState(
                  currentModelId: 'model-one',
                  availableModels: [
                    AcpModelInfo(id: 'model-one', name: 'First'),
                    AcpModelInfo(id: 'model-two', name: 'Second'),
                  ],
                )
              : null,
        ).copyWith(
          activeModel: modelPicker
              ? const AcpActiveModel(id: 'model-one', label: 'First')
              : null,
        );
    final reader = _UsageReader();
    final manager = FakeAcpSessionManager(sessions: [session]);
    await tester.pumpWidget(
      _wrap(
        manager,
        routeKey: key,
        hasActiveSshSession: true,
        connectOnMount: false,
        overrides: [agentManagementServiceProvider.overrideWithValue(reader)],
      ),
    );
    await tester.pump();
    const error = AcpSessionError(
      kind: AcpSessionErrorKind.protocol,
      message: 'Usage limit reached',
      resetTarget: (
        tool: AgentLaunchTool.codex,
        account: 'Codex',
        limit: AcpUsageLimit.weekly,
        fableVersion: null,
      ),
    );
    return (
      reader: reader,
      session: session,
      failed: session.copyWith(error: error),
      emit: (state) => manager.emit(AcpSessionManagerState(sessions: [state])),
    );
  }

  testWidgets(
    'usage offer is revoked on picker changes even when the turn model is latched',
    (tester) async {
      final chat = await pumpResetChat(tester, modelPicker: true);
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsOneWidget);
      final switched = chat.failed.copyWith(
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'model-two',
            options: [
              AcpConfigValue(value: 'model-one', name: 'First'),
              AcpConfigValue(value: 'model-two', name: 'Second'),
            ],
          ),
        ],
      );
      expect(switched.activeModel, chat.failed.activeModel);
      chat.emit(switched);
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      expect(chat.reader.current!(), isFalse);
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      expect(chat.reader.reads, 1);
    },
  );

  testWidgets('a model change during usage confirmation prevents redemption', (
    tester,
  ) async {
    final chat = await pumpResetChat(tester, modelPicker: true);
    chat.emit(chat.failed);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    chat.emit(
      chat.failed.copyWith(
        modelState: const AcpModelState(
          currentModelId: 'model-two',
          availableModels: [AcpModelInfo(id: 'model-two', name: 'Second')],
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use 1 reset'));
    await tester.pumpAndSettle();
    expect(chat.reader.writes, 0);
    expect(find.text('Review'), findsNothing);
  });

  testWidgets(
    'covering a chat cancels pending usage checks and clears displayed offers',
    (tester) async {
      final chat = await pumpResetChat(tester);
      final navigator = Navigator.of(
        tester.element(find.byType(AgentChatScreen)),
      );
      Future<void> leaveAndReturn() async {
        unawaited(
          navigator.push<void>(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Another screen')),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(chat.reader.current!(), isFalse);
        navigator.pop();
        await tester.pumpAndSettle();
      }

      final pending = chat.reader.pendingRead = Completer<AgentUsage?>();
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      await leaveAndReturn();
      expect(chat.reader.current!(), isFalse);
      pending.complete(
        const AgentUsage(
          status: AgentUsageStatus.available,
          resetKey: 'credit',
          resetCredits: 1,
          windows: [AgentUsageWindow(label: 'Weekly', usedPercent: 100)],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      chat.emit(chat.session);
      await tester.pumpAndSettle();
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsOneWidget);
      await leaveAndReturn();
      expect(find.text('Review'), findsNothing);
      expect(chat.reader.reads, 2);
    },
  );

  testWidgets(
    'transcript search preserves the usage offer deadline and read budget',
    (tester) async {
      final chat = await pumpResetChat(tester);
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsOneWidget);
      await tester.pump(const Duration(minutes: 4));
      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('acp-transcript-search-close')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsOneWidget);
      expect(chat.reader.reads, 1);
      await tester.pump(const Duration(minutes: 1, seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      expect(chat.reader.reads, 1);
    },
  );

  testWidgets(
    'usage errors survive a rejected turn restoring its previous transcript model',
    (tester) async {
      final chat = await pumpResetChat(tester, modelPicker: true);
      chat.emit(chat.failed.copyWith(clearActiveModel: true));
      await tester.pumpAndSettle();
      expect(chat.reader.reads, 1);
      expect(find.text('Review'), findsOneWidget);
    },
  );

  testWidgets('background usage failures never replay as foreground offers', (
    tester,
  ) async {
    final chat = await pumpResetChat(tester);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    chat.emit(chat.failed);
    await tester.pump();
    for (final state in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();
    expect(chat.reader.reads, 0);
    expect(find.text('Review'), findsNothing);
  });

  testWidgets(
    'a cached pre-failure usage check gets one delayed refresh while current',
    (tester) async {
      final chat = await pumpResetChat(tester);
      final nearLimit = AgentUsage(
        status: AgentUsageStatus.available,
        checkedAt: DateTime.now().subtract(const Duration(seconds: 5)),
        resetCredits: 1,
        windows: const [AgentUsageWindow(label: 'Weekly', usedPercent: 99)],
      );
      chat.reader.cached = nearLimit;
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      expect(chat.reader.reads, 1);
      expect(find.text('Review'), findsNothing);
      await tester.pump(const Duration(seconds: 15));
      expect(chat.reader.reads, 1);
      chat.reader.cached = null;
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(chat.reader.reads, 2);
      expect(find.text('Review'), findsOneWidget);
      chat.emit(chat.session);
      await tester.pumpAndSettle();
      chat.reader.cached = nearLimit;
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      chat.emit(chat.session);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 45));
      expect(chat.reader.reads, 3);
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 45));
      await tester.pump(const Duration(seconds: 45));
      expect(chat.reader.reads, 5);
    },
  );

  testWidgets(
    'usage reload survives dismissing a pending reset with no rings',
    (tester) async {
      final chat = await pumpResetChat(tester);
      final pending = chat.reader.pendingWrite = Completer<AgentResetOutcome>();
      chat.emit(chat.failed);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use 1 reset'));
      await tester.pumpAndSettle();
      expect(chat.reader.writes, 1);
      await tester.tap(findTooltip('Dismiss reset offer'));
      await tester.pumpAndSettle();
      pending.complete(AgentResetOutcome.unknown);
      await tester.pumpAndSettle();
      expect(chat.reader.reads, 2);
      expect(find.text('Review'), findsNothing);
      expect(find.textContaining('confirm the reset'), findsOneWidget);
    },
  );

  testWidgets(
    'a failed usage-limited chat turn offers one dismissible reset without replaying older errors',
    (tester) async {
      final (:reader, :session, :failed, :emit) = await pumpResetChat(tester);
      emit(
        session.copyWith(
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.protocol,
            message: 'Rate limited',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(reader.reads, 0);
      emit(failed);
      await tester.pumpAndSettle();
      expect(reader.reads, 1);
      expect(find.text('Review'), findsOneWidget);
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Dismiss reset offer'));
      await tester.pumpAndSettle();
      emit(failed.copyWith(title: 'Changed'));
      await tester.pumpAndSettle();
      expect(find.text('Review'), findsNothing);
      expect(reader.reads, 1);
      expect(reader.writes, 0);
      emit(session);
      await tester.pumpAndSettle();
      emit(failed);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use 1 reset'));
      await tester.pumpAndSettle();
      expect(reader.writes, 1);
      expect(find.text('Review'), findsNothing);
      // One read per failed turn and one after redemption.
      expect(reader.reads, 3);
    },
  );

  testWidgets(
    'parent summary and bottom list open the same live subagent window',
    (tester) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      final timeline = AcpTimelineBuilder();
      void add(Map<String, Object?> update, [String? child]) {
        timeline.apply(
          AcpSessionUpdate.fromJson(update),
          childSessionId: child,
        );
      }

      add({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'scout',
        'title': 'Reconnect review',
      });
      add({
        'sessionUpdate': 'tool_call',
        'toolCallId': 'watch',
        'title': 'Watch CI',
        'status': 'in_progress',
      }, 'scout');
      add({
        'sessionUpdate': 'tool_call',
        'toolCallId': 'old',
        'title': 'Old monitor',
        'status': 'in_progress',
      });
      final session = fakeAcpSession(timeline: timeline.snapshot()).copyWith(
        childStates: {
          'scout': (
            status: 'running',
            title: 'Reconnect review',
            description: null,
            canCancel: false,
            stopping: false,
          ),
        },
        liveTools: {
          acpScopedToolId('scout', 'watch'): AcpLiveTool(
            sessionId: 'scout',
            status: 'in_progress',
            title: 'Watch CI',
          ),
        },
      );
      final manager = FakeAcpSessionManager(sessions: [session]);
      addTearDown(manager.dispose);
      // The running tool animates continuously. Settle just the layout and scroll.
      Future<void> settleLayout() async {
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
      }

      await tester.pumpWidget(_wrap(manager, connectOnMount: false));
      await settleLayout();
      expect(find.text('Watch CI'), findsOneWidget);
      final parentActions = tester
          .widget<AcpMessageThread>(find.byType(AcpMessageThread))
          .mcpAppActions!;
      expect(parentActions.callTool, isNotNull);
      expect(parentActions.sendMessage, isNotNull);
      expect(parentActions.updateModelContext, isNotNull);
      final panel = find.byType(AcpOngoingActivityBar);
      await tester.tap(find.text('1 subagent · 2 running'));
      await settleLayout();
      final panelWatch = find.descendant(
        of: panel,
        matching: find.text('Watch CI'),
      );
      expect(panelWatch, findsOneWidget);
      expect(
        find.descendant(of: panel, matching: find.text('Old monitor')),
        findsNothing,
      );
      final panelAgent = find.descendant(
        of: panel,
        matching: find.text('Reconnect review'),
      );
      expect(
        tester.getTopLeft(panelWatch).dy,
        greaterThan(tester.getTopLeft(panelAgent).dy),
      );
      expect(
        tester.getTopLeft(panelWatch).dx,
        greaterThan(tester.getTopLeft(panelAgent).dx),
      );
      await tester.tap(panelWatch);
      await settleLayout();
      expect(find.text('Copilot CLI · '), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Working'),
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (widget) => widget is AcpCardFrame && widget.highlighted,
        ),
        findsOneWidget,
      );
      await tester.pageBack();
      await settleLayout();
      await tester.tap(find.text('Reconnect review'));
      await settleLayout();
      expect(find.text('Copilot CLI · '), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('Working'),
        ),
        findsOneWidget,
      );
      expect(find.text('Watch CI'), findsOneWidget);
      final childActions = tester
          .widget<AcpMessageThread>(find.byType(AcpMessageThread))
          .mcpAppActions!;
      expect(childActions.readResource, isNotNull);
      expect(childActions.readResourceRaw, isNotNull);
      expect(childActions.inspectResourceText, isNotNull);
      expect(childActions.callTool, isNull);
      expect(childActions.sendMessage, isNull);
      expect(childActions.updateModelContext, isNull);
      expect(find.byType(AcpComposer), findsNothing);
      add({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': 'Review complete'},
      }, 'scout');
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(
              timeline: timeline.snapshot(),
              childStates: {
                'scout': (
                  status: 'idle',
                  title: 'Reconnect review',
                  description: null,
                  canCancel: false,
                  stopping: false,
                ),
              },
              liveTools: const {},
            ),
          ],
        ),
      );
      await settleLayout();
      expect(find.text('Review complete'), findsOneWidget);
      expect(find.text('Copilot CLI · '), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('Idle')),
        findsOneWidget,
      );
      await tester.pageBack();
      await settleLayout();
      expect(find.text('Review complete'), findsNothing);
      expect(find.text('Watch CI'), findsNothing);
      // Once idle with no active tools, the subagent leaves the ongoing
      // activity list and remains openable from its inline row in chat.
      expect(panel, findsNothing);
      await tester.tap(find.text('Reconnect review'));
      await settleLayout();
      expect(find.text('Copilot CLI · '), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('Idle')),
        findsOneWidget,
      );
      expect(find.text('Review complete'), findsOneWidget);
      final trimmed = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Retained reply'},
          }),
          childSessionId: 'scout',
        );
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(
              timeline: trimmed.snapshot(),
              childStates: const {},
              liveTools: const {},
            ),
          ],
        ),
      );
      await settleLayout();
      expect(find.text('Retained reply'), findsOneWidget);
      expect(find.text('Reconnect review'), findsOneWidget);
      await tester.pumpWidget(_wrap(manager, showChat: false));
      await settleLayout();
      expect(find.text('Terminal viewport'), findsOneWidget);
      expect(find.text('Reconnect review'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a subagent window follows again from the latest line', (
    tester,
  ) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final timeline = AcpTimelineBuilder();
    void add(Map<String, Object?> update, [String? child]) {
      timeline.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);
    }

    void reply(int index) => add({
      'sessionUpdate': 'agent_message_chunk',
      'messageId': 'reply-$index',
      'content': {
        'type': 'text',
        'text': 'Finding $index\n\n${'It holds up on review. ' * 12}',
      },
    }, 'scout');

    add({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'scout',
      'title': 'Reconnect review',
    });
    for (var index = 0; index < 20; index += 1) {
      reply(index);
    }
    final session = fakeAcpSession(timeline: timeline.snapshot());
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reconnect review'));
    await tester.pumpAndSettle();
    final position = Scrollable.of(
      tester.element(find.textContaining('Finding 19')),
    ).position;
    expect(position.extentAfter, lessThan(1));

    await tester.drag(find.byType(AcpMessageThread), const Offset(0, 500));
    await tester.pumpAndSettle();
    // The way back outlasts the scroll that brought it up.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(position.extentAfter, greaterThan(300));
    expect(promptRailShows(tester), isTrue);

    await tester.tapAt(latestLine(tester));
    await tester.pumpAndSettle();
    expect(position.extentAfter, lessThan(1));

    reply(20);
    manager.emit(
      AcpSessionManagerState(
        sessions: [session.copyWith(timeline: timeline.snapshot())],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Finding 20'), findsOneWidget);
    expect(position.extentAfter, lessThan(1));

    // A tap that cuts a fling short follows too.
    final thread = find.byType(AcpMessageThread);
    await tester.fling(thread, const Offset(0, 300), 4000);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(position.isScrollingNotifier.value, isTrue);
    expect(position.extentAfter, greaterThan(300));
    await tester.tapAt(latestLine(tester));
    await tester.pumpAndSettle();
    expect(position.extentAfter, lessThan(1));
    expect(tester.widget<AcpMessageThread>(thread).followTail, isTrue);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('a session link opens its subagent and Stop reaches the '
      'manager', (tester) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final timeline = AcpTimelineBuilder();
    void add(Map<String, Object?> update, [String? child]) {
      timeline.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);
    }

    add({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'scout',
      'title': 'Reconnect review',
      'description': 'general-purpose',
    });
    add({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'read',
      'title': 'Read notes',
      'status': 'completed',
    }, 'scout');
    add({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'wait',
      'title': 'Wait for review',
      'status': 'completed',
      'content': [
        {'type': 'session', 'sessionId': 'scout'},
      ],
    });
    final session = fakeAcpSession(timeline: timeline.snapshot()).copyWith(
      childStates: {
        'scout': (
          status: 'running',
          title: 'Reconnect review',
          description: 'general-purpose',
          canCancel: true,
          stopping: false,
        ),
      },
    );
    final manager = _SubagentStopManager(sessions: [session]);
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, 'Stop'));
    expect(manager.stoppedSubagents, ['scout']);

    // The activity bar lists the subagent with its summary and Stop.
    final panel = find.byType(AcpOngoingActivityBar);
    await tester.tap(
      find.descendant(of: panel, matching: find.textContaining('1 subagent')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: panel, matching: find.text('Reconnect review')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: panel, matching: find.text('general-purpose')),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(
        of: panel,
        matching: find.widgetWithText(TextButton, 'Stop'),
      ),
    );
    expect(manager.stoppedSubagents, ['scout', 'scout']);

    // The tool card's session link opens the subagent's own window.
    expect(find.text('Read notes'), findsNothing);
    await tester.tap(
      find.text('Copilot CLI · general-purpose · Working').first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Read notes'), findsOneWidget);
    expect(find.text('Copilot CLI · '), findsOneWidget);
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('Working')),
      findsOneWidget,
    );
    expect(find.text('Subagent · general-purpose'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('subagent window displays agent and model for native and '
      'handed-off subagents and updates live when model arrives', (
    tester,
  ) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final timeline = AcpTimelineBuilder()
      ..apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'subagent_update',
          'sessionId': 'handoff-12345678-t1',
          'title': 'Codex · Review calc.py',
          'description': 'Security review',
          '_meta': {
            'monkeyssh': {
              'agent': 'Codex',
              'agentId': 'codex',
              'providerId': AcpBuiltinProviderIds.codex,
            },
          },
        }),
      );
    final session =
        fakeAcpSession(
          modelState: const AcpModelState(
            currentModelId: 'claude-opus-4-6',
            availableModels: [
              AcpModelInfo(id: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
            ],
          ),
          timeline: timeline.snapshot(),
        ).copyWith(
          childStates: const {
            'handoff-12345678-t1': (
              status: 'running',
              title: 'Codex · Review calc.py',
              description: 'Security review',
              canCancel: true,
              stopping: false,
            ),
          },
        );
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);

    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Handoff subagent row shows clean title and Codex without inheriting the
    // parent Claude Opus 4.6 model before Codex reports its own model.
    expect(find.text('Review calc.py'), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.textContaining('Claude Opus 4.6'), findsNothing);

    await tester.tap(find.text('Review calc.py'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Codex · '), findsOneWidget);
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('Working')),
      findsOneWidget,
    );
    expect(find.text('Subagent · Security review'), findsOneWidget);

    // Once Codex reports its model, the open subagent window updates live.
    timeline.apply(
      AcpSessionUpdate.fromJson({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'handoff-12345678-t1',
        '_meta': {
          'monkeyssh': {
            'agent': 'Codex',
            'agentId': 'codex',
            'providerId': AcpBuiltinProviderIds.codex,
            'model': 'GPT-5.4',
          },
        },
      }),
    );
    manager.emit(
      AcpSessionManagerState(
        sessions: [session.copyWith(timeline: timeline.snapshot())],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Codex · GPT-5.4 · '), findsOneWidget);
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('Working')),
      findsOneWidget,
    );

    // Close and reopen while GPT-5.4 is active (so the window gets GPT-5.4 as
    // its opening-time fallback), then clear the model live and verify the app
    // bar drops GPT-5.4 instead of sticking to the opening-time fallback.
    Navigator.of(tester.element(find.text('Codex · GPT-5.4 · '))).pop();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Security review').first);
    await tester.pumpAndSettle();
    expect(find.text('Codex · GPT-5.4 · '), findsOneWidget);

    timeline.apply(
      AcpSessionUpdate.fromJson({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'handoff-12345678-t1',
        'model': null,
      }),
    );
    manager.emit(
      AcpSessionManagerState(
        sessions: [session.copyWith(timeline: timeline.snapshot())],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Codex · GPT-5.4 · '), findsNothing);
    expect(find.text('Codex · '), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'handed-off subagents leave the ongoing subagent list when idle and stay '
    'openable inline in chat',
    (tester) async {
      FluttyTheme.debugUseSystemFonts = true;
      addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
      final key = fakeAcpKey();
      final actions = AcpChatActionsController();
      addTearDown(actions.dispose);
      final timeline = AcpTimelineBuilder();
      void add(Map<String, Object?> update, [String? child]) {
        timeline.apply(
          AcpSessionUpdate.fromJson(update),
          childSessionId: child,
        );
      }

      add({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'handoff-12345678-t1',
        'title': 'Codex · Review calc.py',
        'description': 'Security review',
        '_meta': {
          'monkeyssh': {
            'agent': 'Codex',
            'agentId': 'codex',
            'providerId': AcpBuiltinProviderIds.codex,
            'model': 'GPT-5.4',
          },
        },
      });
      add({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': 'Checked arithmetic overflow.'},
      }, 'handoff-12345678-t1');

      final runningSession =
          fakeAcpSession(key: key, timeline: timeline.snapshot()).copyWith(
            childStates: const {
              'handoff-12345678-t1': (
                status: 'running',
                title: 'Codex · Review calc.py',
                description: 'Security review',
                canCancel: true,
                stopping: false,
              ),
            },
          );
      final manager = FakeAcpSessionManager(sessions: [runningSession]);
      addTearDown(manager.dispose);

      await tester.pumpWidget(
        _wrap(
          manager,
          size: const Size(427, 800),
          embedded: true,
          connectOnMount: false,
          chatActions: actions,
          hostsActivityInBottomBar: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // While running, the handoff subagent appears in the bottom-bar activity
      // chip and work sheet as well as inline in chat.
      final runningChip = actions.activityChip.value;
      expect(runningChip, isNotNull);
      expect(runningChip!.label, '1 subagent · 1 running');

      runningChip.onTap();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AcpAgentWorkSheet), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AcpAgentWorkSheet),
          matching: find.text('Review calc.py'),
        ),
        findsOneWidget,
      );

      // Once the handoff finishes and transitions to idle, it drops out of the
      // open work sheet and clears the bottom-bar activity chip.
      final idleSession = runningSession.copyWith(
        childStates: const {
          'handoff-12345678-t1': (
            status: 'idle',
            title: 'Codex · Review calc.py',
            description: 'Security review',
            canCancel: false,
            stopping: false,
          ),
        },
      );
      manager.emit(AcpSessionManagerState(sessions: [idleSession]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(actions.activityChip.value, isNull);
      expect(
        find.descendant(
          of: find.byType(AcpAgentWorkSheet),
          matching: find.text('No ongoing activity'),
        ),
        findsOneWidget,
      );

      // Close the sheet and open the finished handoff from its inline row in
      // the chat transcript.
      Navigator.of(tester.element(find.byType(AcpAgentWorkSheet))).pop();
      await tester.pumpAndSettle();

      expect(find.text('Review calc.py'), findsOneWidget);
      await tester.tap(find.text('Review calc.py'));
      await tester.pumpAndSettle();
      expect(find.text('Codex · GPT-5.4 · '), findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: find.text('Idle')),
        findsOneWidget,
      );
      expect(find.text('Checked arithmetic overflow.'), findsOneWidget);

      // Returning to chat and starting a follow-up turn brings the handoff
      // subagent back into the live subagent list until it finishes again.
      await tester.pageBack();
      await tester.pumpAndSettle();
      manager.emit(AcpSessionManagerState(sessions: [runningSession]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(actions.activityChip.value?.label, '1 subagent · 1 running');

      manager.emit(AcpSessionManagerState(sessions: [idleSession]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(actions.activityChip.value, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('subagent windows display their prompt as the first message for '
      'both RFD session_message and Copilot task subagents', (tester) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final timeline = AcpTimelineBuilder();
    void add(Map<String, Object?> update, [String? child]) {
      timeline.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);
    }

    // RFD subagent (Claude/Codex): prompt arrives as incoming session_message.
    add({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'rfd-scout',
      'title': 'RFD Scout',
      'description': 'Explore',
    });
    add({
      'sessionUpdate': 'session_message',
      'messageId': 'm-rfd',
      'senderSessionId': 'session-1',
      'recipientSessionId': 'rfd-scout',
      'content': [
        {'type': 'text', 'text': 'Check auth guards in router.dart'},
      ],
    }, 'rfd-scout');
    add({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': 'All auth guards verified.'},
    }, 'rfd-scout');

    // Copilot CLI subagent: prompt lives in the launching tool call's rawInput.
    add({
      'sessionUpdate': 'tool_call',
      'toolCallId': 'tc-task-1',
      'title': 'Explore widgets',
      'status': 'completed',
      'rawInput': {
        'agent_type': 'explore',
        'description': 'Explore widgets',
        'prompt': 'List every subagent widget file',
      },
    });
    add({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'copilot-task:tc-task-1',
      'title': 'Copilot Scout',
      'description': 'Explore widgets',
    });
    add({
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': 'Found acp_subagent_window.dart.'},
    }, 'copilot-task:tc-task-1');

    final session = fakeAcpSession(timeline: timeline.snapshot());
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();

    // Open RFD subagent window and verify prompt renders visibly as first
    // message above the agent reply (not hidden in a collapsed status row).
    await tester.tap(find.text('RFD Scout'));
    await tester.pumpAndSettle();
    final rfdPrompt = find.descendant(
      of: find.byType(AcpUserPromptView),
      matching: find.text(
        'Check auth guards in router.dart',
        findRichText: true,
      ),
    );
    final rfdReply = find.text('All auth guards verified.', findRichText: true);
    expect(rfdPrompt, findsOneWidget);
    expect(rfdReply, findsOneWidget);
    expect(find.text('Main agent → RFD Scout'), findsNothing);
    expect(
      tester.getTopLeft(rfdPrompt).dy,
      lessThan(tester.getTopLeft(rfdReply).dy),
    );

    await tester.pageBack();
    await tester.pumpAndSettle();

    // Open Copilot subagent window and verify prompt extracted from rawInput
    // renders visibly above the subagent reply.
    await tester.tap(find.text('Copilot Scout'));
    await tester.pumpAndSettle();
    final copilotPrompt = find.descendant(
      of: find.byType(AcpUserPromptView),
      matching: find.text(
        'List every subagent widget file',
        findRichText: true,
      ),
    );
    final copilotReply = find.text(
      'Found acp_subagent_window.dart.',
      findRichText: true,
    );
    expect(copilotPrompt, findsOneWidget);
    expect(copilotReply, findsOneWidget);
    expect(
      tester.getTopLeft(copilotPrompt).dy,
      lessThan(tester.getTopLeft(copilotReply).dy),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a message between agents opens at its place in the other '
      'transcript', (tester) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final timeline = AcpTimelineBuilder();
    void add(Map<String, Object?> update, [String? child]) {
      timeline.apply(AcpSessionUpdate.fromJson(update), childSessionId: child);
    }

    add({
      'sessionUpdate': 'subagent_update',
      'sessionId': 'scout',
      'title': 'Scout',
    });
    void message(String id, String text, {bool body = true}) {
      for (final incoming in [true, false]) {
        add({
          'sessionUpdate': 'session_message',
          'messageId': incoming ? '$id-in' : '$id-out',
          'senderSessionId': 'session-1',
          'recipientSessionId': 'scout',
          if (incoming)
            'senderMessageId': '$id-out'
          else
            'recipientMessageId': '$id-in',
          if (body || incoming)
            'content': [
              {'type': 'text', 'text': text},
            ],
        }, incoming ? 'scout' : null);
      }
    }

    message('first', 'Check the router first');
    for (var i = 0; i < 40; i++) {
      add({
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'reply-$i',
        'content': {'type': 'text', 'text': 'Router finding $i'},
      }, 'scout');
    }
    message('second', 'Now check the guards', body: false);
    for (var i = 0; i < 40; i++) {
      add({
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'later-$i',
        'content': {'type': 'text', 'text': 'Guard finding $i'},
      }, 'scout');
    }

    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(timeline: timeline.snapshot())],
    );
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();

    final rows = find.widgetWithText(ListTile, 'Main agent → Scout');
    expect(rows, findsNWidgets(2));
    Finder open(int row) => find.descendant(
      of: rows.at(row),
      matching: findTooltip('Show in Scout'),
    );
    Finder prompt(String text) => find.descendant(
      of: find.byType(AcpUserPromptView),
      matching: find.text(text, findRichText: true),
    );

    await tester.tap(open(0));
    await tester.pumpAndSettle();
    expect(find.byType(AcpSubagentWindow), findsOneWidget);
    expect(prompt('Check the router first').hitTestable(), findsOneWidget);
    expect(find.text('Guard finding 39', findRichText: true), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();

    // Without text of its own, the whole row opens the message.
    await tester.tap(find.text('Main agent → Scout').at(1));
    await tester.pumpAndSettle();
    expect(prompt('Now check the guards').hitTestable(), findsOneWidget);
    expect(find.text('Guard finding 39', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a subagent request names it by its title, else its '
      'description', (tester) async {
    for (final (fields, owner) in [
      (
        {'title': 'probe subagent', 'description': 'general-purpose'},
        'probe subagent',
      ),
      ({'description': 'Explore'}, 'Explore'),
      (<String, Object?>{}, 'Subagent'),
    ]) {
      final timeline = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'scout',
            ...fields,
          }),
        );
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            timeline: timeline.snapshot(),
            pendingPermissions: [
              AcpPendingPermission(
                requestKey: 'req-1',
                sessionId: 'scout',
                toolCallId: 'tool-1',
                title: 'Bash',
                options: const [
                  AcpPermissionOption(
                    id: 'allow-1',
                    name: 'Allow once',
                    kind: AcpPermissionOptionKind.allowOnce,
                  ),
                ],
                requestedAt: DateTime(2026),
              ),
            ],
          ),
        ],
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(_wrap(manager, connectOnMount: false));
      await tester.pumpAndSettle();
      expect(find.text('$owner · Allow Bash?'), findsOneWidget);
    }
  });

  testWidgets('keeps the preview and retained history steady across retries', (
    tester,
  ) async {
    final session = fakeAcpSession(status: AcpConnectionStatus.initializing)
        .copyWith(restoringSession: true);
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);
    final previews = <String>[];
    await tester.pumpWidget(
      _wrap(
        manager,
        embedded: true,
        connectOnMount: false,
        onNativePreviewChanged: (_, preview) {
          if (preview != null) previews.add(preview.lines.first.text);
        },
      ),
    );
    await tester.pumpAndSettle();

    Future<void> show(AcpSessionState next) async {
      manager.emit(AcpSessionManagerState(sessions: [next]));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    final starting = find.byKey(const ValueKey('native-agent-starting'));
    final loader = tester.element(starting);
    await show(session.copyWith(status: AcpConnectionStatus.reconnecting));
    await show(session);
    expect(tester.element(starting), same(loader));
    expect(previews, ['resuming']);

    // An in-place restore can already have a transcript. A transport retry
    // shouldn't add and remove a row under the last reply.
    final retained = session.copyWith(
      status: AcpConnectionStatus.connecting,
      timeline: fakeAcpTimeline('Last reply'),
    );
    await show(retained);
    final reply = find.text('Last reply', findRichText: true);
    final bounds = tester.getRect(reply);
    final retry = retained.copyWith(status: AcpConnectionStatus.reconnecting);
    await show(retry);
    expect(find.text('resuming Copilot CLI'), findsOneWidget);
    expect(find.text('Reconnecting to the agent…'), findsNothing);
    expect(tester.getRect(reply), bounds);

    // If setup completes offline, the ongoing outage is now actionable.
    await show(retry.copyWith(restoringSession: false));
    final banner = find.text('reattaching session');
    expect(banner, findsOneWidget);
    expect(tester.getSemantics(banner).label, 'reattaching session');
    expect(find.text('Reconnecting to the agent…'), findsOneWidget);
  });

  group('a new session still being set up', () {
    final setupKey = fakeAcpKey(acpSessionId: '');
    final namedKey = fakeAcpKey(acpSessionId: 'session-9');

    // The setup banner animates until the agent is ready.
    Future<void> pumpSetup(WidgetTester tester) async {
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Finder composerField() => find.descendant(
      of: find.byType(AcpComposer),
      matching: find.byType(EditableText),
    );

    testWidgets(
      'publishes the same native preview again when setup names the chat',
      (tester) async {
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: setupKey,
              timeline: fakeAcpTimeline('Same reply'),
            ),
          ],
        );
        addTearDown(manager.dispose);
        final keys = <AcpSessionKey>[];
        await tester.pumpWidget(
          _wrap(
            manager,
            routeKey: setupKey,
            embedded: true,
            connectOnMount: false,
            onNativePreviewChanged: (key, preview) {
              if (preview?.lines.any((line) => line.text == 'Same reply') ??
                  false) {
                keys.add(key);
              }
            },
          ),
        );
        await pumpSetup(tester);
        expect(keys, [setupKey]);
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              fakeAcpSession(
                key: namedKey,
                timeline: fakeAcpTimeline('Same reply'),
              ),
            ],
            selectedKey: namedKey.value,
          ),
        );
        await pumpSetup(tester);
        expect(keys, [setupKey, namedKey]);
      },
    );

    testWidgets('queues a prompt and keeps the composer when setup names '
        'the session', (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: setupKey,
            status: AcpConnectionStatus.initializing,
          ),
        ],
      );
      addTearDown(manager.dispose);
      final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: setupKey,
          embedded: true,
          connectOnMount: false,
          onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
        ),
      );
      await pumpSetup(tester);

      expect(find.text('starting Copilot CLI'), findsOneWidget);
      await tester.enterText(composerField(), 'start on this');
      await tester.pump();
      await tester.tap(findTooltip('Queue message'));
      await pumpSetup(tester);
      expect(
        (manager.sentPrompts.single.single as AcpTextContent).text,
        'start on this',
      );
      expect(manager.sentPromptKeys.single, setupKey);

      await tester.enterText(composerField(), 'still typing');
      await tester.pump();
      final editing = tester.state<EditableTextState>(composerField());
      manager.emit(
        AcpSessionManagerState(
          sessions: [fakeAcpSession(key: namedKey)],
          selectedKey: namedKey.value,
        ),
      );
      await pumpSetup(tester);

      expect(rekeyed, [(setupKey, namedKey)]);
      // Kept selected by the manager, it is the chat to come back to.
      expect(manager.selected, [namedKey.value]);
      // The same field: what was typed, the caret and the keyboard stay.
      expect(tester.state<EditableTextState>(composerField()), same(editing));
      expect(find.text('still typing'), findsOneWidget);
      expect(find.text('initializing native chat'), findsNothing);
      await tester.tap(findTooltip('Send'));
      await pumpSetup(tester);
      expect(manager.sentPromptKeys.last, namedKey);
    });

    testWidgets('shows why setup failed, keeps the draft, and starts the '
        'session again', (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: setupKey,
            status: AcpConnectionStatus.initializing,
          ),
        ],
      );
      addTearDown(manager.dispose);
      final retryKey = fakeAcpKey(bridgeId: 'bridge-2', acpSessionId: '');
      manager.retrySetupState = fakeAcpSession(
        key: retryKey,
        status: AcpConnectionStatus.initializing,
      );
      final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
      var exits = 0;
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: setupKey,
          embedded: true,
          connectOnMount: false,
          onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          onExitEmbedded: () => exits++,
        ),
      );
      await pumpSetup(tester);
      await tester.enterText(composerField(), 'keep this');
      await tester.pump();

      manager.setupFailures[setupKey.value] = const AcpSetupFailure(
        error: AcpSessionError(
          kind: AcpSessionErrorKind.providerExited,
          message: 'The native agent process exited.',
        ),
        providerLabel: 'Copilot CLI',
        returnedPromptCount: 1,
      );
      // What was queued during setup comes back to the composer.
      manager.returnedPrompts[setupKey.value] = [
        const [AcpTextContent('sent during setup')],
      ];
      manager.emit(AcpSessionManagerState());
      manager.returnedRevision.value++;
      await pumpSetup(tester);

      expect(exits, 0);
      expect(find.text('couldn’t start Copilot CLI'), findsOneWidget);
      expect(
        find.text(
          'The native agent process exited. Your message wasn’t sent. It '
          'will be in the composer when you start again.',
        ),
        findsOneWidget,
      );
      expect(manager.returnedPrompts, isEmpty);

      await tester.tap(find.text('Retry'));
      await pumpSetup(tester);

      expect(manager.retriedSetups, [setupKey]);
      expect(rekeyed, [(setupKey, retryKey)]);
      expect(find.text('couldn’t start Copilot CLI'), findsNothing);
      expect(find.text('sent during setup\n\nkeep this'), findsOneWidget);
    });

    testWidgets('says so when the new start fails while its chat is not on '
        'screen', (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: setupKey,
            status: AcpConnectionStatus.initializing,
          ),
        ],
      );
      addTearDown(manager.dispose);
      final retryKey = fakeAcpKey(bridgeId: 'bridge-2', acpSessionId: '');
      manager.retrySetupState = fakeAcpSession(
        key: retryKey,
        status: AcpConnectionStatus.initializing,
      );
      final outcome = manager.retrySetupOutcome =
          Completer<AcpSessionLaunchResult>();
      final opened = <AcpSessionKey>[];
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: setupKey,
          embedded: true,
          connectOnMount: false,
          onSessionChanged: opened.add,
          navigatorKey: appNavigatorKey,
        ),
      );
      await pumpSetup(tester);
      const failure = AcpSetupFailure(
        error: AcpSessionError(
          kind: AcpSessionErrorKind.providerExited,
          message: 'The native agent process exited.',
        ),
        providerLabel: 'Copilot CLI',
      );
      manager.setupFailures[setupKey.value] = failure;
      manager.emit(AcpSessionManagerState());
      await pumpSetup(tester);
      await tester.tap(find.text('Retry'));
      await pumpSetup(tester);
      expect(manager.retriedSetups, [setupKey]);

      // Another screen covers the new chat before its setup fails.
      unawaited(
        appNavigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('elsewhere')),
          ),
        ),
      );
      await pumpSetup(tester);
      manager.setupFailures[retryKey.value] = failure;
      manager.emit(AcpSessionManagerState());
      outcome.complete(AcpSessionLaunchFailed(retryKey, failure.error));
      await pumpSetup(tester);

      expect(find.text('Copilot CLI couldn’t start.'), findsOneWidget);
      await tester.tap(find.text('Show'));
      await pumpSetup(tester);
      expect(opened, [retryKey]);
    });

    testWidgets('returns to the terminal when setup ends without a session', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(key: setupKey, status: AcpConnectionStatus.connecting),
        ],
      );
      addTearDown(manager.dispose);
      var exits = 0;
      var explicitExits = 0;
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: setupKey,
          embedded: true,
          connectOnMount: false,
          onExitEmbedded: () => explicitExits++,
          onEmbeddedSetupRemoved: () => exits++,
        ),
      );
      await pumpSetup(tester);

      manager.emit(AcpSessionManagerState());
      await pumpSetup(tester);
      expect(exits, 1);
      expect(explicitExits, 0);
    });

    testWidgets(
      'choosing provider terminal sign-in during Retry releases the retry '
      'guard and retries setup after sign-in exits 0',
      (tester) async {
        final ssh = MockSshService();
        final sshSession = MockSshSession();
        when(() => sshSession.connectionId).thenReturn(7);
        when(() => sshSession.hostId).thenReturn(setupKey.hostId);
        when(() => sshSession.remoteIsWindows).thenReturn(false);
        when(() => ssh.getSessionsForHost(setupKey.hostId))
            .thenReturn(<SshSession>[sshSession]);
        final ptyCommands = <String>[];
        when(
          () => sshSession.execute(
            any(),
            pty: any(named: 'pty', that: isNotNull),
          ),
        ).thenAnswer((invocation) async {
          ptyCommands.add(invocation.positionalArguments.single as String);
          final exec = MockSSHSession();
          when(() => exec.stdout)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => exec.stderr)
              .thenAnswer((_) => const Stream<Uint8List>.empty());
          when(() => exec.done).thenAnswer((_) async {});
          when(() => exec.exitCode).thenReturn(0);
          when(exec.close).thenReturn(null);
          return exec;
        });

        final retryKey = fakeAcpKey(
          bridgeId: 'bridge-after-signin',
          acpSessionId: 'session-after-signin',
        );
        final manager = _RetryProviderSignInManager(
          initialSession: fakeAcpSession(
            key: setupKey,
            status: AcpConnectionStatus.initializing,
          ),
          finalSession: fakeAcpSession(key: retryKey),
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(
            manager,
            routeKey: setupKey,
            embedded: true,
            connectOnMount: false,
            sshService: ssh,
          ),
        );
        await pumpSetup(tester);

        manager.setupFailures[setupKey.value] = const AcpSetupFailure(
          error: AcpSessionError(
            kind: AcpSessionErrorKind.authenticationRequired,
            message: 'Sign in to Copilot CLI.',
          ),
          providerLabel: 'Copilot CLI',
        );
        manager.emit(AcpSessionManagerState());
        await pumpSetup(tester);

        await tester.tap(find.text('Retry'));
        await pumpSetup(tester);

        // Choose the provider terminal sign-in option inside the auth sheet.
        final sheetButton = find.descendant(
          of: find.byType(AcpAuthMethodSheet),
          matching: find.text('Sign in in terminal'),
        );
        expect(sheetButton, findsOneWidget);
        await tester.tap(sheetButton);
        await tester.pumpAndSettle();

        expect(ptyCommands, hasLength(1));
        expect(manager.stoppedUnusedBridges, [setupKey.value]);
        // Second retry must run after sign-in finishes (not blocked by
        // _retryingSetup).
        expect(manager.retriedSetups, [setupKey, setupKey]);
        expect(find.text('couldn’t start Copilot CLI'), findsNothing);
      },
    );
  });

  testWidgets(
    'subagent follows streamed replies after scrolling back to the end',
    (tester) async {
      final timeline = AcpTimelineBuilder()
        ..apply(
          AcpSessionUpdate.fromJson({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'scout',
            'title': 'Scout',
          }),
        );
      void append(String text) => timeline.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': text},
        }),
        childSessionId: 'scout',
      );
      append(List.filled(40, 'Progress update').join('\n\n'));
      final session = fakeAcpSession(timeline: timeline.snapshot());
      final manager = FakeAcpSessionManager(sessions: [session]);
      addTearDown(manager.dispose);
      await tester.pumpWidget(_wrap(manager, connectOnMount: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scout'));
      await tester.pumpAndSettle();

      final thread = find.byType(AcpMessageThread);
      bool follows() => tester.widget<AcpMessageThread>(thread).followTail;
      final scrollable = find
          .descendant(of: thread, matching: find.byType(Scrollable))
          .first;
      final position = tester.state<ScrollableState>(scrollable).position
        ..pointerScroll(-300);
      await tester.pumpAndSettle();
      expect(follows(), isFalse);

      final gesture = await tester.startGesture(tester.getCenter(scrollable));
      await gesture.moveBy(const Offset(0, -400));
      await tester.pump();
      expect(follows(), isFalse);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(follows(), isTrue);

      position.pointerScroll(-300);
      await tester.pumpAndSettle();
      await tester.fling(scrollable, const Offset(0, -180), 2500);
      await tester.pumpAndSettle();
      expect(follows(), isTrue);

      append('\n\nFinal report');
      manager.emit(
        AcpSessionManagerState(
          sessions: [session.copyWith(timeline: timeline.snapshot())],
        ),
      );
      await tester.pumpAndSettle();
      expect(position.extentAfter, lessThanOrEqualTo(2));
    },
  );

  testWidgets(
    'nested subagent windows keep their workspace and back navigation',
    (tester) async {
      final timeline = AcpTimelineBuilder();
      void add(Map<String, Object?> update, [String? child]) => timeline.apply(
        AcpSessionUpdate.fromJson(update),
        childSessionId: child,
      );
      add({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'scout',
        'title': 'Scout',
      });
      add({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'nested',
        'title': 'Verifier',
      }, 'scout');
      add({
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': '[Open source](lib/main.dart)'},
      }, 'nested');
      final session = fakeAcpSession(timeline: timeline.snapshot());
      Uri? opened;
      await _pumpWithSftpRoute(
        tester,
        session,
        (uri) => opened = uri,
        sessionManager: _ChildWorkspaceManager([session]),
      );
      expect(find.text('Verifier'), findsNothing);
      await tester.tap(find.text('Scout'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Verifier'));
      await tester.pumpAndSettle();
      await tapSelectableSubstring(tester, 'Open source');
      await tester.pumpAndSettle();
      expect(opened?.queryParameters['cwd'], '/work/child');
      await tester.tap(find.text('SFTP browser'));
      await tester.pumpAndSettle();
      expect(find.text('Verifier'), findsWidgets);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Verifier'), findsOneWidget);
      expect(find.text('Open source', findRichText: true), findsNothing);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(AcpComposer), findsOneWidget);
      expect(find.byType(AcpOngoingActivityBar), findsNothing);
      expect(find.text('Scout'), findsOneWidget);

      await tester.tap(findTooltip('Search chat'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AcpTranscriptSearchBar),
          matching: find.byType(TextField),
        ),
        'Open source',
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scout'));
      await tester.pumpAndSettle();
      expect(find.text('Verifier'), findsWidgets);
      expect(
        find.byKey(const ValueKey('acp-search-match-highlight')),
        findsOneWidget,
      );
    },
  );

  testWidgets('trimmed live activity stays inspectable above the composer', (
    tester,
  ) async {
    FluttyTheme.debugUseSystemFonts = true;
    addTearDown(() => FluttyTheme.debugUseSystemFonts = false);
    final session = fakeAcpSession().copyWith(
      childStates: {
        'scout': (
          status: 'running',
          title: 'Reconnect review',
          description: null,
          canCancel: false,
          stopping: false,
        ),
      },
      liveTools: {
        acpScopedToolId('scout', 'watch'): AcpLiveTool(
          sessionId: 'scout',
          status: 'pending',
          title: 'Watch CI',
        ),
      },
    );
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();
    final panel = find.byType(AcpOngoingActivityBar);
    for (final title in ['Reconnect review', 'Watch CI']) {
      await tester.tap(find.text('1 subagent · 1 running · 1 queued'));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: panel, matching: find.text(title)));
      await tester.pumpAndSettle();
      expect(find.textContaining('has been trimmed'), findsOneWidget);
      if (title == 'Reconnect review') {
        expect(find.text('Copilot CLI · '), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.text('Working'),
          ),
          findsOneWidget,
        );
        await tester.pageBack();
      } else {
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text(title),
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
      }
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'Run this stages the whole Bash block without running or sending',
    (tester) async {
      const code = 'git status -sb\n  git diff --stat HEAD';
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(timeline: fakeAcpTimeline('```bash\n$code\n```')),
        ],
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(_wrap(manager, connectOnMount: false));
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Run this'));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('acp-composer-field')),
      );
      expect(field.focusNode!.hasFocus, isTrue);
      expect(field.controller!.text, '!$code');
      expect(
        field.controller!.selection,
        const TextSelection.collapsed(offset: code.length + 1),
      );
      expect(findTooltip('Run command'), findsOneWidget);
      expect(find.text('Send output to agent'), findsOneWidget);
      expect(find.byType(AcpInlineTerminalCard), findsNothing);
      expect(manager.sentPrompts, isEmpty);
    },
  );

  testWidgets(
    'Run this reopens the keyboard when Back left the field focused',
    (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(timeline: fakeAcpTimeline('```bash\npwd\n```')),
        ],
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(_wrap(manager, connectOnMount: false));
      await tester.pumpAndSettle();
      await _openComposer(tester);
      expect(tester.testTextInput.isVisible, isTrue);
      await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
      expect(tester.testTextInput.isVisible, isFalse);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('acp-composer-field')),
      );
      expect(field.focusNode!.hasFocus, isTrue);

      await tester.tap(findTooltip('Run this'));
      await tester.pumpAndSettle();
      expect(field.controller!.text, '!pwd');
      expect(tester.testTextInput.isVisible, isTrue);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('Run this preserves the draft if another device takes over', (
    tester,
  ) async {
    final session = fakeAcpSession(
      timeline: fakeAcpTimeline('```bash\npwd\n```'),
    );
    final manager = FakeAcpSessionManager(sessions: [session]);
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();
    final composer =
        tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
          ..setText('Keep this note');
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Run this'));
    await tester.pumpAndSettle();

    final held = session.copyWith(
      attached: false,
      status: AcpConnectionStatus.detached,
      transportState: MonkeyMuxAcpTransportState(
        status: MonkeyMuxAcpTransportStatus.heldElsewhere,
        bridgeId: session.key.bridgeId,
        lastDeliveredSequence: 0,
        writer: MonkeyMuxAcpRemoteWriter(
          label: 'iPad',
          lastActiveAt: DateTime(2026),
          leaseLost: false,
        ),
      ),
    );
    manager.emit(AcpSessionManagerState(sessions: [held]));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace text'));
    await tester.pumpAndSettle();

    expect(composer.text, 'Keep this note');
    expect(findTooltip('Copy code'), findsOneWidget);
    expect(findTooltip('Run this'), findsNothing);
    // A takeover after staging should also leave the script unsent.
    manager.emit(AcpSessionManagerState(sessions: [session]));
    composer.setText('');
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Run this'));
    await tester.pumpAndSettle();
    expect(composer.canSend, isTrue);
    manager.emit(AcpSessionManagerState(sessions: [held]));
    await tester.pumpAndSettle();
    expect(composer.canSend, isFalse);
    expect(await composer.send(), isFalse);
    expect(composer.text, '!pwd');
    expect(find.byType(AcpInlineTerminalCard), findsNothing);
  });

  testWidgets('Run this protects drafts and keeps a Bash negation separate', (
    tester,
  ) async {
    const code = '! test -f build.log';
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(timeline: fakeAcpTimeline('```bash\n$code\n```')),
      ],
    );
    addTearDown(manager.dispose);
    await tester.pumpWidget(_wrap(manager, connectOnMount: false));
    await tester.pumpAndSettle();
    final composer =
        tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
          ..setText('Keep this note');
    await tester.pumpAndSettle();

    await tester.tap(findTooltip('Run this'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(composer.text, 'Keep this note');

    await tester.tap(findTooltip('Run this'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Replace text'));
    await tester.pumpAndSettle();
    expect(composer.sendsShellOutput, isTrue);
    expect(composer.shellCommandText, code);
    expect(find.byType(AcpInlineTerminalCard), findsNothing);
    expect(manager.sentPrompts, isEmpty);
  });

  for (final (markdown, path) in [
    ('lib/main.dart:42', 'lib/main.dart'),
    ('`lib/main.dart`', 'lib/main.dart'),
    ('```text\nlib/main.dart:42\n```', 'lib/main.dart'),
    ('[source](lib/main.dart)', 'lib/main.dart'),
    ('[source](./main.dart)', 'main.dart'),
    ('[source](/tmp/report%21)', '/tmp/report!'),
    ('[source](lib/my%20file.dart)', 'lib/my file.dart'),
    ('[source](lib/my%2520file.dart)', 'lib/my%20file.dart'),
    ('`/tmp/my%20file.dart`', '/tmp/my%20file.dart'),
    ('[source](file:///tmp/a%20b.txt)', '/tmp/a b.txt'),
    ('[source](file:///tmp/a%20b.txt:42)', '/tmp/a b.txt'),
    (r'C:\Users\dev\main.dart', 'C:/Users/dev/main.dart'),
  ]) {
    testWidgets('native path $markdown opens SFTP with the session cwd', (
      tester,
    ) async {
      final session = fakeAcpSession(timeline: fakeAcpTimeline(markdown));
      Uri? opened;
      await _pumpWithSftpRoute(tester, session, (uri) => opened = uri);
      final label = markdown.startsWith('[source]')
          ? 'source'
          : markdown.startsWith('```')
          ? 'lib/main.dart'
          : markdown.replaceAll('`', '');
      await tapSelectableSubstring(tester, label);
      await tester.pumpAndSettle();
      expect(find.text('SFTP browser'), findsOneWidget);
      expect(opened?.path, '/sftp/${session.key.hostId}');
      expect(opened?.queryParameters, {
        'path': path,
        'cwd': session.cwd,
        'connectionId': '7',
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a file resource opens its decoded path and reports failures', (
    tester,
  ) async {
    final session = fakeAcpSession(
      timeline: AcpTimeline(
        entries: [
          AcpMessageEntry(
            order: 0,
            role: AcpMessageRole.user,
            content: const [
              AcpResourceLinkContent(
                name: 'my notes.txt',
                uri: 'file:///tmp/my%20notes.txt',
              ),
            ],
          ),
        ],
      ),
    );
    Uri? opened;
    await _pumpWithSftpRoute(tester, session, (uri) => opened = uri);
    await tester.tap(find.text('my notes.txt'));
    await tester.pumpAndSettle();
    expect(opened?.queryParameters['path'], '/tmp/my notes.txt');

    await tester.tap(find.text('SFTP browser'));
    await tester.pumpAndSettle();
    expect(find.text('Could not open in SFTP'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1100.0]) {
    testWidgets(
      'standalone chat clears a stale keyboard inset at width $width',
      (tester) async {
        final size = Size(width, 800);
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1;
        mockKeyboardVisibilityChannel(tester);
        final keyboard = SystemKeyboardVisibilityController.instance
          ..debugSetVisible(visible: null);
        final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
        addTearDown(() {
          keyboard.debugSetVisible(visible: null);
          tester.view
            ..resetPhysicalSize()
            ..resetDevicePixelRatio();
          manager.dispose();
        });
        await tester.pumpWidget(
          _wrap(
            manager,
            size: size,
            mediaPadding: const EdgeInsets.only(bottom: 34),
            mediaViewInsets: const EdgeInsets.only(bottom: 300),
          ),
        );
        await tester.pumpAndSettle();

        final composer = find.byType(AcpComposer);
        // Until the platform responds, keep normal keyboard avoidance.
        expect(tester.getBottomLeft(composer).dy, 500);
        keyboard.debugSetVisible(visible: true);
        await tester.enterText(find.byType(TextField), 'Keep this draft');
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(composer).dy, 500);

        // System Back can hide the IME without clearing focus or its old inset.
        // The inset is only dropped once it has stopped moving.
        keyboard.debugSetVisible(visible: false);
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(composer).dy, 500);
        await tester.pump(staleKeyboardInsetDelay);
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(composer).dy, 766);
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .focusNode
              .hasFocus,
          isTrue,
        );
        expect(find.text('Keep this draft'), findsOneWidget);

        keyboard.debugSetVisible(visible: true);
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(composer).dy, 500);
      },
    );
  }

  testWidgets('unrelated session updates do not rebuild the conversation', (
    tester,
  ) async {
    final current = fakeAcpSession(
      timeline: fakeAcpTimeline('Current conversation'),
    );
    final other = fakeAcpSession(key: fakeAcpKey(acpSessionId: 'other'));
    final manager = FakeAcpSessionManager(sessions: [current, other]);
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();
    final thread = tester.widget<AcpMessageThread>(
      find.byType(AcpMessageThread),
    );
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          current,
          other.copyWith(timeline: fakeAcpTimeline('Unrelated update')),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      identical(
        tester.widget<AcpMessageThread>(find.byType(AcpMessageThread)),
        thread,
      ),
      isTrue,
    );
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          current.copyWith(timeline: fakeAcpTimeline('Current updated')),
          other,
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Current updated'), findsOneWidget);
  });

  testWidgets('a reply that streams in leaves the composer as it is', (
    tester,
  ) async {
    final session =
        fakeAcpSession(
          timeline: fakeAcpTimeline('Started'),
          modelState: const AcpModelState(
            currentModelId: 'model-one',
            availableModels: [
              AcpModelInfo(id: 'model-one', name: 'First'),
              AcpModelInfo(id: 'model-two', name: 'Second'),
            ],
          ),
        ).copyWith(
          activeModel: const AcpActiveModel(id: 'model-one', label: 'First'),
        );
    final manager = FakeAcpSessionManager(sessions: [session]);
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();
    final composer = find.byType(AcpComposer);
    final before = tester.widget(composer);

    for (final reply in ['Started now', 'Started now, still going']) {
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(
              timeline: fakeAcpTimeline(reply),
              lastActivityAt: DateTime(2026, 12, 22, 0, 0, reply.length),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(reply), findsOneWidget);
      expect(tester.widget(composer), same(before));
    }

    manager.emit(
      AcpSessionManagerState(
        sessions: [
          session.copyWith(
            modelState: AcpModelState(
              currentModelId: 'model-two',
              availableModels: session.modelState!.availableModels,
            ),
            activeModel: const AcpActiveModel(id: 'model-two', label: 'Second'),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget(composer), isNot(same(before)));
    expect(
      find.descendant(of: composer, matching: find.textContaining('Second')),
      findsOneWidget,
    );
  });

  testWidgets('renders the live timeline and composer on mobile', (
    tester,
  ) async {
    final session = fakeAcpSession(
      timeline: fakeAcpTimeline('Hello from the agent'),
    );
    await tester.pumpWidget(_wrap(FakeAcpSessionManager(sessions: [session])));
    await tester.pumpAndSettle();

    expect(find.byType(AcpMessageThread), findsOneWidget);
    expect(find.textContaining('Hello from the agent'), findsOneWidget);
    expect(find.byType(AcpComposer), findsOneWidget);
    expect(findTooltip('MonkeyMux windows'), findsOneWidget);
    expect(findTooltip('Session settings'), findsNothing);
    expect(findTooltip('Chat actions'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Session settings'), findsOneWidget);
  });

  testWidgets('empty state exposes accelerators and fallback YOLO mode', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(findTooltip('Switch agent session'), findsOneWidget);
    expect(
      find.textContaining('Tap the title to switch sessions'),
      findsOneWidget,
    );
    expect(find.text('Ask'), findsOneWidget);
    expect(find.text('Permission'), findsNothing);

    await _openComposer(tester);
    await tester.tap(findTooltip('Change permission'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('YOLO').last);
    await tester.pumpAndSettle();
    expect(manager.autoApprovePermissionSets, [true]);
  });

  testWidgets('empty native chat has a preview before a quick trip back', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
    addTearDown(manager.dispose);
    final snapshots = <AcpNativePreviewSnapshot?>[];
    await tester.pumpWidget(
      _wrap(
        manager,
        embedded: true,
        connectOnMount: false,
        onNativePreviewChanged: (_, snapshot) => snapshots.add(snapshot),
      ),
    );
    await tester.pump();
    expect(snapshots, hasLength(1));
    expect(snapshots.single!.lines.single.kind, AcpNativePreviewKind.status);
    expect(snapshots.single!.lines.single.text, 'No messages yet');
    manager.emit(
      AcpSessionManagerState(
        sessions: [fakeAcpSession(timeline: fakeAcpTimeline('First reply'))],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(snapshots.last!.lines.last.text, 'First reply');
    expect(snapshots.last!.lines.length, 1);
  });

  testWidgets('a working agent with no transcript names its activity', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(promptStatus: AcpPromptStatus.streaming)],
    );
    addTearDown(manager.dispose);
    final snapshots = <AcpNativePreviewSnapshot?>[];
    await tester.pumpWidget(
      _wrap(
        manager,
        embedded: true,
        connectOnMount: false,
        onNativePreviewChanged: (_, snapshot) => snapshots.add(snapshot),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(snapshots.last!.indeterminate, isTrue);
    expect(snapshots.last!.lines.single.text, 'working');
  });

  testWidgets('publishes a throttled native connection preview', (
    tester,
  ) async {
    final previews = <String?>[];
    final nativePreviews = <AcpNativePreviewSnapshot?>[];
    final previewKeys = <AcpSessionKey>[];
    final session = fakeAcpSession(
      timeline: fakeAcpTimeline('Preview from the native agent'),
    );
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [session]),
        embedded: true,
        onPreviewChanged: (key, preview) {
          previewKeys.add(key);
          previews.add(preview);
        },
        onNativePreviewChanged: (_, preview) => nativePreviews.add(preview),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(previews, isNotEmpty);
    expect(previewKeys.single.value, fakeAcpKey().value);
    expect(previews.last, contains('Preview from the native agent'));
    expect(nativePreviews, isNotEmpty);
    expect(
      nativePreviews.last!.lines.any(
        (line) =>
            line.kind == AcpNativePreviewKind.agent &&
            line.text.contains('Preview from the native agent'),
      ),
      isTrue,
    );
  });

  testWidgets('Pi model picker reads scope metadata and expands all models', (
    tester,
  ) async {
    final sftp = MockSftpClient();
    final settingsFile = MockSftpFile();
    final settingsBytes = Uint8List.fromList(
      utf8.encode('{"enabledModels":["anthropic/*:high"]}'),
    );
    const globalSettingsPath = '/home/demo/.pi/agent/settings.json';
    when(() => sftp.absolute('.')).thenAnswer((_) async => '/home/demo');
    when(() => sftp.stat(any(), followLink: false))
        .thenAnswer((invocation) async {
          final path = invocation.positionalArguments.single as String;
          if (path == globalSettingsPath) {
            return SftpFileAttrs(size: settingsBytes.length);
          }
          throw StateError('missing optional project settings');
        });
    when(() => sftp.open(globalSettingsPath))
        .thenAnswer((_) async => settingsFile);
    when(settingsFile.read).thenAnswer((_) => Stream.value(settingsBytes));
    when(settingsFile.close).thenAnswer((_) async {});

    final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.pi);
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          key: key,
          providerLabel: 'Pi',
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'anthropic/claude-sonnet',
              options: [
                AcpConfigValue(
                  value: 'anthropic/claude-sonnet',
                  name: 'anthropic/Claude Sonnet',
                ),
                AcpConfigValue(value: 'openai/gpt-5', name: 'openai/GPT-5'),
                AcpConfigValue(
                  value: 'google/gemini-pro',
                  name: 'google/Gemini Pro',
                ),
              ],
            ),
          ],
        ),
      ],
    );

    await tester.pumpWidget(
      _wrap(
        manager,
        routeKey: key,
        hasActiveSshSession: true,
        sftpClient: sftp,
      ),
    );
    await tester.pumpAndSettle();

    await _openComposer(tester);
    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    expect(find.text('Model'), findsOneWidget);
    expect(find.text('Scoped models'), findsOneWidget);
    expect(find.text('anthropic/Claude Sonnet'), findsNWidgets(2));
    expect(find.text('openai/GPT-5'), findsNothing);
    expect(find.text('google/Gemini Pro'), findsNothing);

    await tester.tap(find.text('Show all models'));
    await tester.pumpAndSettle();
    expect(find.text('All models'), findsOneWidget);
    expect(find.text('anthropic/Claude Sonnet'), findsNWidgets(2));
    expect(find.text('openai/GPT-5'), findsOneWidget);
    expect(find.text('google/Gemini Pro'), findsOneWidget);
  });

  testWidgets('a model menu with many grouped models opens one group at a '
      'time', (tester) async {
    AcpConfigValueGroup group(String id, String name) => AcpConfigValueGroup(
      id: id,
      name: name,
      options: [
        for (var index = 1; index <= 7; index++)
          AcpConfigValue(value: '$id/m$index', name: '$name model $index'),
      ],
    );
    final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.openCode);
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          key: key,
          providerLabel: 'OpenCode',
          configOptions: [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'claude/m2',
              groups: [group('claude', 'Claude'), group('codex', 'Codex')],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager, routeKey: key));
    await tester.pumpAndSettle();
    await _openComposer(tester);

    // The pill names the active model without a long group prefix.
    expect(find.text('Claude model 2'), findsOneWidget);
    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    // The group of the model in use is open; the other is one row.
    final semantics = tester.ensureSemantics();
    try {
      expect(find.text('Claude model 2'), findsWidgets);
      expect(find.text('Claude model 7'), findsOneWidget);
      expect(find.text('Codex'), findsOneWidget);
      expect(find.text('Codex model 1'), findsNothing);
      expect(
        tester.getSemantics(
          find.byKey(const ValueKey('acp-quick-selector-group-Claude')),
        ),
        isSemantics(hasExpandedState: true, isExpanded: true),
      );
      expect(
        tester.getSemantics(
          find.byKey(const ValueKey('acp-quick-selector-group-Codex')),
        ),
        isSemantics(hasExpandedState: true, isExpanded: false),
      );

      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();
      expect(find.text('Claude model 7'), findsNothing);
      expect(
        tester.getSemantics(
          find.byKey(const ValueKey('acp-quick-selector-group-Codex')),
        ),
        isSemantics(hasExpandedState: true, isExpanded: true),
      );
      await tester.tap(find.text('Codex model 3'));
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, [('model', 'codex/m3')]);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'a model menu groups Hermes-style provider-prefixed models under a section '
    'header without repeating or clipping names',
    (tester) async {
      final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.hermes);
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: key,
            providerLabel: 'Hermes',
            modelState: const AcpModelState(
              currentModelId: 'openai-codex:gpt-6.2-codex',
              availableModels: [
                AcpModelInfo(
                  id: 'openai-codex:gpt-6.2-codex',
                  name: 'ChatGPT or Codex Subscription · gpt-6.2-codex',
                  description:
                      'Provider: ChatGPT or Codex Subscription • current',
                ),
                AcpModelInfo(
                  id: 'openai-codex:gpt-6.2-codex-mini',
                  name: 'ChatGPT or Codex Subscription · gpt-6.2-codex-mini',
                  description: 'Provider: ChatGPT or Codex Subscription',
                ),
                AcpModelInfo(
                  id: 'openai-codex:gpt-6.2-codex-max',
                  name: 'ChatGPT or Codex Subscription · gpt-6.2-codex-max',
                  description: 'Provider: ChatGPT or Codex Subscription',
                ),
              ],
            ),
          ),
        ],
      );
      await tester.pumpWidget(_wrap(manager, routeKey: key));
      await tester.pumpAndSettle();
      await _openComposer(tester);

      // The pill shows the model name rather than the long provider prefix.
      expect(find.text('gpt-6.2-codex'), findsOneWidget);
      expect(
        find.text('ChatGPT or Codex Subscription · gpt-6.2-codex'),
        findsNothing,
      );

      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();

      // The provider appears once as a section header and each row shows only
      // the model name.
      expect(find.text('ChatGPT or Codex Subscription'), findsOneWidget);
      expect(find.text('gpt-6.2-codex-mini'), findsOneWidget);
      expect(find.text('gpt-6.2-codex-max'), findsOneWidget);
      expect(
        find.text('Provider: ChatGPT or Codex Subscription'),
        findsNothing,
      );

      await tester.tap(find.text('gpt-6.2-codex-max'));
      await tester.pumpAndSettle();
      expect(manager.modelSets, ['openai-codex:gpt-6.2-codex-max']);
    },
  );

  testWidgets('a model menu wraps long model names instead of clipping them '
      'horizontally', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const shortName = 'gpt-6.2';
    const longName =
        'anthropic/claude-opus-4-6-20260501-extended-thinking-high-reasoning-preview';
    final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.openCode);
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          key: key,
          providerLabel: 'OpenCode',
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'short',
              options: [
                AcpConfigValue(value: 'short', name: shortName),
                AcpConfigValue(value: 'long', name: longName),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager, routeKey: key));
    await tester.pumpAndSettle();
    await _openComposer(tester);

    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();

    final shortItem = find.widgetWithText(MenuItemButton, shortName);
    final longItem = find.widgetWithText(MenuItemButton, longName);
    expect(shortItem, findsOneWidget);
    expect(longItem, findsOneWidget);

    final shortRect = tester.getRect(shortItem);
    final longRect = tester.getRect(longItem);
    final longTextRect = tester.getRect(find.text(longName));

    // Wrapping keeps the label inside the menu button and expands the row
    // vertically instead of hard-clipping the text past the right edge.
    expect(longTextRect.right, lessThanOrEqualTo(longRect.right));
    expect(longRect.width, lessThanOrEqualTo(360));
    expect(longRect.left, greaterThanOrEqualTo(0));
    expect(longRect.right, lessThanOrEqualTo(390));
    expect(longRect.height, greaterThan(shortRect.height));
  });

  testWidgets('a chat switches directly to another agent from the model menu '
      'with context carry-over even when host agent handoff is off and '
      'loadSession is unsupported', (tester) async {
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(database.close);
    final key = fakeAcpKey();
    final manager = _HandoffManager(
      sessions: [
        fakeAcpSession(
          key: key,
          capabilities: const AcpAgentCapabilities(),
          timeline: fakeAcpTimeline('What we said so far'),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              currentValue: 'sonnet',
              category: 'model',
              options: [
                AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                AcpConfigValue(value: 'opus', name: 'Opus'),
              ],
            ),
          ],
        ),
      ],
    );
    final codexLaunch = AcpLaunchCommand(executable: '/usr/bin/codex-acp');
    final agents = [
      ..._handoffAgents.where((agent) => agent.id != 'codex'),
      AcpHandoffAgent(
        id: 'codex',
        providerId: AcpBuiltinProviderIds.codex,
        label: 'Codex',
        command: '/usr/bin/codex-acp',
        launchCommand: codexLaunch,
      ),
    ];
    final switched = fakeAcpKey(
      providerId: AcpBuiltinProviderIds.codex,
      bridgeId: 'bridge-2',
      acpSessionId: 'codex-session-1',
    );
    // The first try fails and leaves this chat as it is.
    manager.handOffResults.addAll([
      AcpSessionLaunchFailed(
        key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'Codex could not start right now.',
        ),
      ),
      AcpSessionLaunchStarted(switched),
    ]);
    final opened = <AcpSessionKey>[];
    final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
    await tester.pumpWidget(
      _wrap(
        manager,
        routeKey: key,
        embedded: true,
        onSessionChanged: opened.add,
        onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
        overrides: _handoffOverrides(
          manager,
          agents,
          settings: SettingsService(database),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _openComposer(tester);

    final visibility = ProviderScope.containerOf(
      tester.element(find.byType(AgentChatScreen)),
    ).read(hiddenAgentToolsProvider(key.hostId).notifier);
    await visibility.setHidden(AgentLaunchTool.codex, hidden: true);
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    expect(find.text('Hand off to'), findsNothing);
    expect(find.text('Codex'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await visibility.setHidden(AgentLaunchTool.codex, hidden: false);
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    // The agents that can take over, below this agent's own models. The
    // chat's own agent and one that cannot start are not among them.
    expect(find.text('Opus'), findsOneWidget);
    expect(find.text('Hand off to'), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Pi'), findsNothing);
    expect(
      find.byKey(const ValueKey('acp-quick-selector-action-copilot')),
      findsNothing,
    );

    await tester.tap(find.text('Codex'));
    await tester.pumpAndSettle();
    expect(find.text('Codex could not start right now.'), findsOneWidget);
    expect(rekeyed, isEmpty);
    expect(opened, isEmpty);
    // The notice lies over the composer until it goes.
    tester
        .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first)
        .removeCurrentSnackBar();
    await tester.pumpAndSettle();

    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex'));
    await tester.pumpAndSettle();
    // Switching hands off in place with carried conversation context, keeping
    // the chat in the same window via onSessionRekeyed.
    expect(manager.handedOffSessions.last.key, key);
    expect(
      manager.handedOffSessions.last.providerId,
      AcpBuiltinProviderIds.codex,
    );
    expect(manager.handOffLaunchOverrides.last, codexLaunch);
    expect(
      manager.handOffPendingContexts.last?.sourceAgentLabel,
      'Copilot CLI',
    );
    expect(
      manager.handOffPendingContexts.last?.note,
      contains('What we said so far'),
    );
    expect(manager.configOptionSets, isEmpty);
    expect(rekeyed, [(key, switched)]);
    expect(opened, isEmpty);
  });

  testWidgets(
    'handing off an embedded native chat stays in the same window and keeps '
    'draft text without duplicating it',
    (tester) async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final settings = SettingsService(database);
      final draftStore = AcpComposerDraftStore(settings);
      final oldKey = fakeAcpKey();
      final provisionalKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.codex,
        bridgeId: 'bridge-2',
        acpSessionId: '',
      );
      final finalKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.codex,
        bridgeId: 'bridge-2',
        acpSessionId: 'codex-session-1',
      );
      final handoffGate = Completer<void>();
      final manager =
          _HandoffManager(
              sessions: [
                fakeAcpSession(
                  key: oldKey,
                  timeline: fakeAcpTimeline('Work so far'),
                  configOptions: const [
                    AcpSelectConfigOption(
                      id: 'model',
                      name: 'Model',
                      currentValue: 'sonnet',
                      category: 'model',
                      options: [
                        AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                      ],
                    ),
                  ],
                ),
              ],
            )
            ..handOffPublishedState = fakeAcpSession(
              key: provisionalKey,
              providerLabel: 'Codex',
              status: AcpConnectionStatus.connecting,
            )
            ..handOffGate = handoffGate
            ..handOffSessionState = fakeAcpSession(
              key: finalKey,
              providerLabel: 'Codex',
            );
      addTearDown(manager.dispose);

      final opened = <AcpSessionKey>[];
      final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: oldKey,
          embedded: true,
          onSessionChanged: opened.add,
          onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          overrides: [
            ..._handoffOverrides(manager, _handoffAgents, settings: settings),
            acpComposerDraftStoreProvider.overrideWithValue(draftStore),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await _openComposer(tester);
      final field = find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'Keep this draft across handoff');
      await tester.pump();

      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex'));
      await tester.pump();

      // Rekeyed in place on provisional publish while preserving the draft.
      expect(rekeyed, [(oldKey, provisionalKey)]);
      expect(opened, isEmpty);
      final composer = tester
          .widget<AcpComposer>(find.byType(AcpComposer))
          .controller;
      expect(composer.text, 'Keep this draft across handoff');
      expect(composer.sessionKey, provisionalKey);

      handoffGate.complete();
      await tester.pumpAndSettle();

      expect(rekeyed, [(oldKey, provisionalKey), (provisionalKey, finalKey)]);
      expect(opened, isEmpty);
      expect(composer.sessionKey, finalKey);
      expect(composer.text, 'Keep this draft across handoff');
      expect(
        draftStore.peek(AcpComposerDraftIdentity.of(finalKey))?.draft.text,
        'Keep this draft across handoff',
      );
      expect(
        (await draftStore.open(AcpComposerDraftIdentity.of(oldKey)))
            .draft
            .isEmpty,
        isTrue,
      );
    },
  );

  testWidgets(
    'handing off a standalone native chat keeps the view mounted and preserves '
    'draft text',
    (tester) async {
      final oldKey = fakeAcpKey();
      final finalKey = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.codex,
        bridgeId: 'bridge-2',
        acpSessionId: 'codex-session-1',
      );
      final manager =
          _HandoffManager(
              sessions: [
                fakeAcpSession(
                  key: oldKey,
                  timeline: fakeAcpTimeline('Work so far'),
                  configOptions: const [
                    AcpSelectConfigOption(
                      id: 'model',
                      name: 'Model',
                      currentValue: 'sonnet',
                      category: 'model',
                      options: [
                        AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                      ],
                    ),
                  ],
                ),
              ],
            )
            ..handOffSessionState = fakeAcpSession(
              key: finalKey,
              providerLabel: 'Codex',
            );
      addTearDown(manager.dispose);

      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: oldKey,
          overrides: _handoffOverrides(manager, _handoffAgents),
        ),
      );
      await tester.pumpAndSettle();

      await _openComposer(tester);
      final field = find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'Standalone draft text');
      await tester.pump();

      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();

      final composer = tester
          .widget<AcpComposer>(find.byType(AcpComposer))
          .controller;
      expect(composer.sessionKey, finalKey);
      expect(composer.text, 'Standalone draft text');
    },
  );

  testWidgets(
    'a chat with pending handoff context shows a dismissible banner',
    (tester) async {
      final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.codex);
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(key: key, providerLabel: 'Codex').copyWith(
            pendingHandoffContext: const AcpPendingHandoffContext(
              sourceAgentLabel: 'Claude Code',
              sourceModelLabel: 'Sonnet',
              note: 'carried context',
            ),
          ),
        ],
      );
      await tester.pumpWidget(_wrap(manager, routeKey: key, embedded: true));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('acp-chat-handoff-context-banner')),
        findsOneWidget,
      );
      expect(find.text('Handed off from Claude Code · Sonnet'), findsOneWidget);
      expect(
        find.text('Context will be sent with your next message'),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('acp-chat-handoff-context-dismiss')),
      );
      await tester.pumpAndSettle();

      expect(manager.clearedPendingHandoffKeys, [key]);
      expect(
        find.byKey(const ValueKey('acp-chat-handoff-context-banner')),
        findsNothing,
      );
    },
  );

  testWidgets('a handed-off chat opens with the earlier conversation', (
    tester,
  ) async {
    final earlier = AcpTimelineBuilder();
    for (final (role, text) in [
      ('user', 'Check the parser bug'),
      ('agent', 'Found an off-by-one.'),
    ]) {
      earlier.apply(
        AcpSessionUpdate.fromJson({
          'sessionUpdate': '${role}_message_chunk',
          'messageId': role,
          'content': {'type': 'text', 'text': text},
        }),
      );
    }
    final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.codex);
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(key: key, providerLabel: 'Codex').copyWith(
          pendingHandoffContext: buildAcpHandoffContext(
            timeline: earlier.snapshot(),
            sourceAgentLabel: 'Claude Code',
          ),
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager, routeKey: key, embedded: true));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Check the parser bug', findRichText: true),
      findsWidgets,
    );
    expect(
      find.textContaining('Found an off-by-one.', findRichText: true),
      findsWidgets,
    );
    expect(
      find.byKey(const ValueKey('acp-chat-handoff-context-banner')),
      findsOneWidget,
    );
  });

  testWidgets(
    'switching agents re-resolves the target launch command after permission policy changes',
    (tester) async {
      final key = fakeAcpKey(providerId: AcpBuiltinProviderIds.codex);
      final switched = fakeAcpKey(
        hostId: key.hostId,
        bridgeId: 'b-copilot-ask',
        acpSessionId: 's-copilot-ask',
      );
      final copilotYolo = AcpLaunchCommand(
        executable: '/opt/bin/copilot',
        arguments: const ['--acp', '--yolo'],
      );
      final copilotAsk = AcpLaunchCommand(
        executable: '/opt/bin/copilot',
        arguments: const ['--acp'],
      );
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: key,
            providerLabel: 'Codex',
            timeline: fakeAcpTimeline('Work done so far'),
            configOptions: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                currentValue: 'gpt-5',
                category: 'model',
                options: [AcpConfigValue(value: 'gpt-5', name: 'GPT-5')],
              ),
            ],
          ).copyWith(permissionPolicy: AcpPermissionPolicy.yolo),
        ],
      )..startNewSessionResults.add(AcpSessionLaunchStarted(switched));
      final dynamicAgents = _PolicyAwareHandoffAgents(
        yoloAgents: [
          AcpHandoffAgent(
            id: 'copilot',
            providerId: AcpBuiltinProviderIds.copilotCli,
            label: 'Copilot CLI',
            command: '/opt/bin/copilot --acp --yolo',
            safeCommand: '/opt/bin/copilot --acp',
            launchCommand: copilotYolo,
          ),
        ],
        askAgents: [
          AcpHandoffAgent(
            id: 'copilot',
            providerId: AcpBuiltinProviderIds.copilotCli,
            label: 'Copilot CLI',
            command: '/opt/bin/copilot --acp',
            launchCommand: copilotAsk,
          ),
        ],
      );
      final service = AcpHandoffService(
        manager: manager,
        agents: dynamicAgents,
        isEnabledForHost: (_) => false,
      );
      addTearDown(service.dispose);

      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: key,
          embedded: true,
          onSessionChanged: (_) {},
          overrides: [acpHandoffServiceProvider.overrideWithValue(service)],
        ),
      );
      await tester.pumpAndSettle();

      // Switch policy from YOLO down to Ask after initial discovery ran in YOLO.
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            manager.state
                .byKeyValue(key.value)!
                .copyWith(permissionPolicy: AcpPermissionPolicy.ask),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await _openComposer(tester);
      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copilot CLI'));
      await tester.pumpAndSettle();

      expect(
        manager.handedOffSessions.single.providerId,
        AcpBuiltinProviderIds.copilotCli,
      );
      expect(manager.handOffLaunchOverrides.single, copilotAsk);
      expect(
        manager.handOffLaunchOverrides.single!.arguments,
        isNot(contains('--yolo')),
      );
    },
  );

  testWidgets(
    'a chat offers no other agent when no other host agent can start',
    (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            configOptions: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                currentValue: 'sonnet',
                category: 'model',
                options: [
                  AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                  AcpConfigValue(value: 'opus', name: 'Opus'),
                ],
              ),
            ],
          ),
        ],
      );
      await tester.pumpWidget(
        _wrap(
          manager,
          overrides: _handoffOverrides(manager, const [
            AcpHandoffAgent(
              id: 'copilot',
              providerId: 'builtin:copilot-cli',
              label: 'Copilot CLI',
              command: 'copilot --acp',
            ),
            AcpHandoffAgent.unavailable(
              id: 'pi',
              providerId: AcpBuiltinProviderIds.pi,
              label: 'Pi',
              problem: 'Not set up.',
            ),
          ]),
        ),
      );
      await tester.pumpAndSettle();
      await _openComposer(tester);
      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      expect(find.text('Opus'), findsOneWidget);
      expect(find.text('Hand off to'), findsNothing);
    },
  );

  testWidgets('a chat going back to an earlier message cannot be handed off', (
    tester,
  ) async {
    final timeline = AcpTimelineBuilder();
    for (final update in <Map<String, Object?>>[
      {
        'sessionUpdate': 'user_message',
        'messageId': 'u1',
        'content': [
          {'type': 'text', 'text': 'Refactor the parser'},
        ],
      },
      {
        'sessionUpdate': 'cursor_update',
        'cursorId': 'before:u1',
        'anchor': {
          'type': 'user_message',
          'messageId': 'u1',
          'position': 'before',
        },
        'capabilities': {'rewind': <String, Object?>{}},
      },
    ]) {
      timeline.apply(AcpSessionUpdate.fromJson(update));
    }
    final rewind = Completer<AcpRewindResult>();
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          timeline: timeline.snapshot(),
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              currentValue: 'sonnet',
              category: 'model',
              options: [
                AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                AcpConfigValue(value: 'opus', name: 'Opus'),
              ],
            ),
          ],
        ),
      ],
    )..onRewind = () => rewind.future;
    addTearDown(manager.dispose);
    await tester.pumpWidget(
      _wrap(manager, overrides: _handoffOverrides(manager, _handoffAgents)),
    );
    await tester.pumpAndSettle();

    Future<void> expectHandoff(Matcher matcher) async {
      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      expect(find.text('Opus'), findsOneWidget);
      expect(find.text('Hand off to'), matcher);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byKey(const ValueKey('acp-entry-corner')).first);
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Edit message'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Edit message'));
    await tester.pumpAndSettle();
    await _openComposer(tester);
    await expectHandoff(findsNothing);

    rewind.complete((error: null, mayHaveRemoved: false));
    await tester.pumpAndSettle();
    await expectHandoff(findsOneWidget);
  });

  testWidgets('selector captions stay legible on every terminal theme', (
    tester,
  ) async {
    final session = fakeAcpSession(
      configOptions: const [
        AcpSelectConfigOption(
          id: 'model',
          name: 'Model',
          currentValue: 'sonnet',
          category: 'model',
          options: [
            AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
            AcpConfigValue(value: 'opus', name: 'Opus'),
          ],
        ),
      ],
    );
    final themes = [
      FluttyTheme.dark,
      for (final terminalTheme in TerminalThemes.all)
        FluttyTheme.fromTerminalTheme(
          terminalTheme,
          brightness: terminalTheme.isDark ? Brightness.dark : Brightness.light,
        ),
    ];
    for (final theme in themes) {
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(
            sessions: [session.copyWith(autoApprovePermissions: true)],
          ),
          embedded: true,
          theme: theme,
        ),
      );
      // One step longer than the theme transition, not a frame for each part.
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      final caption = tester.widget<Text>(find.text('model'));
      final pill = theme.colorScheme.surfaceContainerHighest;
      expect(
        contrastRatio(Color.alphaBlend(caption.style!.color!, pill), pill),
        greaterThanOrEqualTo(4.5),
      );
      final permissionCaption = tester.widget<Text>(find.text('permission'));
      final permissionFill =
          (tester
                      .widget<Ink>(
                        find.byKey(
                          const ValueKey('acp-quick-selector-pill-Permission'),
                        ),
                      )
                      .decoration!
                  as BoxDecoration)
              .color!;
      expect(
        contrastRatio(
          Color.alphaBlend(permissionCaption.style!.color!, permissionFill),
          permissionFill,
        ),
        greaterThanOrEqualTo(4.5),
      );
    }
  });

  testWidgets(
    'keeps session controls reachable in a scrollable row at 320 px',
    (tester) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            configOptions: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                currentValue: 'sonnet',
                category: 'model',
                options: [
                  AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                  AcpConfigValue(value: 'opus', name: 'Opus'),
                ],
              ),
              AcpSelectConfigOption(
                id: 'effort',
                name: 'Reasoning effort',
                currentValue: 'medium',
                category: 'thought',
                options: [
                  AcpConfigValue(value: 'medium', name: 'Medium'),
                  AcpConfigValue(value: 'high', name: 'High'),
                ],
              ),
              AcpBooleanConfigOption(
                id: 'yolo',
                name: 'Auto-approve',
                category: 'permissions',
                currentValue: false,
              ),
              AcpSelectConfigOption(
                id: 'fast-mode',
                name: 'Fast mode',
                currentValue: 'off',
                category: 'model_config',
                options: [
                  AcpConfigValue(value: 'off', name: 'Off'),
                  AcpConfigValue(value: 'on', name: 'On'),
                ],
              ),
            ],
            modeState: const AcpSessionModeState(
              currentModeId: 'code',
              availableModes: [
                AcpSessionMode(id: 'code', name: 'Code'),
                AcpSessionMode(id: 'ask', name: 'Ask'),
              ],
            ),
          ),
        ],
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(320, 640));
      await tester.pumpWidget(
        _wrap(
          manager,
          size: const Size(320, 640),
          embedded: true,
          preferredFontSize: 20,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(AgentChatScreen)).width, 320);
      expect(tester.takeException(), isNull);
      await _openComposer(tester);

      expect(find.byType(AppBar), findsNothing);
      expect(find.text('Sonnet'), findsOneWidget);
      expect(find.text('Off'), findsOneWidget);
      final controls = find.byKey(const ValueKey('acp-composer-controls'));
      final scrollable = find.descendant(
        of: controls,
        matching: find.byType(Scrollable),
      );
      expect(scrollable, findsOneWidget);
      final scrollState = tester.state<ScrollableState>(scrollable);
      expect(scrollState.position.pixels, 0);
      expect(scrollState.position.maxScrollExtent, greaterThan(0));
      final viewport = tester.getRect(controls);
      for (final label in ['Sonnet', 'Off']) {
        expect(find.text(label).hitTestable(), findsOneWidget);
        expect(
          viewport.overlaps(tester.getRect(find.text(label))),
          isTrue,
          reason: '$label should be visible before scrolling',
        );
      }
      // Each pill names what it selects in a caption.
      expect(find.text('Model'), findsNothing);
      expect(find.text('Fast mode'), findsNothing);
      for (final caption in ['model', 'fast mode']) {
        expect(find.text(caption).hitTestable(), findsOneWidget);
      }
      final permissionPill = find.byKey(const ValueKey('permission-mode-pill'));
      final modelPill = find.byKey(
        const ValueKey('acp-quick-selector-pill-Model'),
      );
      // Ink paints on its nearest Material, so that Material must sit inside
      // the scroll viewport or pills scrolled out of view leave their
      // backgrounds painted beside the composer.
      expect(
        find.descendant(
          of: controls,
          matching: find
              .ancestor(of: modelPill, matching: find.byType(Material))
              .first,
        ),
        findsOneWidget,
      );
      final selectorContext = tester.element(find.text('Sonnet'));
      final modelLabel = tester.widget<Text>(find.text('Sonnet'));
      // Inter's own line is about 1.21 em; a shorter one clips descenders once
      // the label is ellipsized.
      expect(modelLabel.style?.height, greaterThanOrEqualTo(1.3));
      expect(MediaQuery.of(selectorContext).textScaler.scale(14), 14);
      final semantics = tester.ensureSemantics();
      expect(
        tester.getSemantics(
          find.ancestor(of: modelPill, matching: find.byType(Semantics)).first,
        ),
        isSemantics(
          label: 'Model: Sonnet',
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
        ),
      );
      semantics.dispose();

      // Scroll the actual selector viewport so lazy children must be built and
      // revealed, rather than counting cached children outside the viewport.
      for (final entry in const {
        'model': 'Sonnet',
        'fast mode': 'Off',
        'effort': 'Medium',
        'mode': 'Code',
        'permission': 'Ask',
      }.entries) {
        final pill = findTooltip('Change ${entry.key}');
        final pillLabel = find.text(entry.value);
        await tester.scrollUntilVisible(pill, 80, scrollable: scrollable);
        await tester.pumpAndSettle();
        expect(pillLabel, findsOneWidget);
        expect(pillLabel.hitTestable(), findsOneWidget);
        expect(pill.hitTestable(), findsOneWidget);
        final pillRect = tester.getRect(pill);
        expect(pillRect.left, greaterThanOrEqualTo(viewport.left));
        expect(pillRect.right, lessThanOrEqualTo(viewport.right));
      }
      expect(tester.getSize(permissionPill).height, 44);
      expect(
        find.ancestor(of: permissionPill, matching: find.byType(ListView)),
        findsOneWidget,
        reason:
            'permission belongs in the same scrolling row as every selector',
      );
      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      expect(find.ancestor(of: controls, matching: surface), findsOneWidget);

      await tester.scrollUntilVisible(
        findTooltip('Change model'),
        -80,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('Sonnet')).dy,
        greaterThan(tester.getTopLeft(find.byType(AcpComposer)).dy),
      );

      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Opus').last);
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, contains(('model', 'opus')));

      await tester.scrollUntilVisible(
        findTooltip('Change fast mode'),
        80,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(find.text('Off'), findsOneWidget);
      await tester.tap(findTooltip('Change fast mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('On').last);
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, contains(('fast-mode', 'on')));

      await tester.scrollUntilVisible(
        findTooltip('Change effort'),
        80,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Change effort'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('High').last);
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, contains(('effort', 'high')));

      await tester.scrollUntilVisible(
        findTooltip('Change mode'),
        80,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Change mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(MenuItemButton, 'Ask'));
      await tester.pumpAndSettle();
      expect(manager.modeSets, contains('ask'));

      await tester.scrollUntilVisible(
        findTooltip('Change permission'),
        80,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Change permission'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('YOLO').last);
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, contains(('yolo', true)));
      expect(tester.takeException(), isNull);
    },
  );

  for (final embedded in [false, true]) {
    testWidgets(
      'slash autocomplete keeps a multiline composer visible with the keyboard '
      '${embedded ? 'embedded' : 'standalone'}',
      (tester) async {
        const size = Size(390, 800);
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final inset = ValueNotifier<double>(0);
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              availableCommands: [
                for (var index = 0; index < 24; index++)
                  AcpAvailableCommand(
                    name: 'command-$index',
                    description:
                        'A command with a description that wraps '
                        'onto another line on a phone.',
                  ),
              ],
            ),
          ],
        );
        addTearDown(() {
          manager.dispose();
          inset.dispose();
        });
        await tester.pumpWidget(
          _wrap(
            manager,
            embedded: embedded,
            keyboardInset: inset,
            overrides: [
              settingsServiceProvider.overrideWithValue(
                MemorySettingsService(),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final field = find.byType(TextField);
        final draft = '${List.filled(12, 'A line of the draft').join('\n')}\n';
        await tester.enterText(field, draft);
        inset.value = 400;
        await tester.pumpAndSettle();

        final surface = find.byKey(const ValueKey('acp-composer-surface'));
        final before = tester.getRect(surface);
        final editable = tester.element(find.byType(EditableText));
        await tester.enterText(field, '$draft/');
        await tester.pumpAndSettle();

        void expectComposerVisible({double keyboardShift = 0}) {
          final rect = tester.getRect(surface);
          expect(rect, before.shift(Offset(0, -keyboardShift)));
          expect(rect.top, greaterThanOrEqualTo(0));
          expect(rect.bottom, lessThanOrEqualTo(size.height - inset.value));
          expect(tester.element(find.byType(EditableText)), same(editable));
          expect(field.hitTestable(), findsOneWidget);
          expect(findTooltip('Send').hitTestable(), findsOneWidget);
          expect(tester.takeException(), isNull);
        }

        expectComposerVisible();
        final picker = find.byKey(const ValueKey('acp-slash-picker'));
        final pickerRect = tester.getRect(picker);
        expect(pickerRect.top, greaterThanOrEqualTo(embedded ? 0 : 56));
        expect(pickerRect.bottom, lessThanOrEqualTo(before.top));
        expect(pickerRect.height, lessThan(240));

        inset.value = 510;
        await tester.pumpAndSettle();
        expectComposerVisible(keyboardShift: 110);
        expect(tester.getSize(picker).height, lessThan(pickerRect.height));
        inset.value = 400;
        await tester.pumpAndSettle();
        expectComposerVisible();

        await tester.scrollUntilVisible(
          find.text('/command-23'),
          100,
          scrollable: find.descendant(
            of: picker,
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('/command-23'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('/command-23'));
        await tester.pumpAndSettle();
        expect(picker, findsNothing);
        expect(
          tester.widget<TextField>(field).controller!.text,
          '$draft/command-23 ',
        );
        expectComposerVisible();
      },
    );
  }

  testWidgets('Copilot offers Fusion once when Auto is repeated', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'sonnet',
              options: [
                AcpConfigValue(value: 'auto', name: 'Auto'),
                AcpConfigValue(value: 'auto', name: 'Copilot Fusion'),
                AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();
    await _openComposer(tester);
    await tester.tap(findTooltip('Change model'));
    await tester.pumpAndSettle();
    expect(find.text('Copilot Fusion'), findsOneWidget);
    await tester.tap(find.text('Copilot Fusion'));
    await tester.pumpAndSettle();
    expect(manager.configOptionSets, [('model', 'auto')]);
  });

  testWidgets('Copilot Fusion tier is set with the model command', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          availableCommands: const [
            AcpAvailableCommand(name: 'model', description: ''),
          ],
          configOptions: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'auto',
              options: [
                AcpConfigValue(value: 'auto', name: 'Auto'),
                AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    // The pill asks for a tier until one is chosen: Copilot does not report
    // the tier in use.
    final pill = find.byKey(
      const ValueKey('acp-quick-selector-pill-Fusion tier'),
    );
    expect(find.text('Copilot Fusion'), findsOneWidget);
    expect(
      find.descendant(of: pill, matching: find.text('fusion tier')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: pill, matching: find.text('Choose')),
      findsOneWidget,
    );

    await _openComposer(tester);
    await tester.tap(findTooltip('Change fusion tier'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('High').last);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: pill, matching: find.text('High')),
      findsOneWidget,
    );

    // Copilot refuses a tier that a managed setting locks.
    manager.promptError = StateError('locked');
    await tester.tap(findTooltip('Change fusion tier'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Max').last);
    await tester.pumpAndSettle();
    expect(find.text('Could not change fusion tier.'), findsOneWidget);
    expect(
      find.descendant(of: pill, matching: find.text('High')),
      findsOneWidget,
    );
    // A command Copilot refuses or the user cancels ends without an error.
    manager
      ..promptError = null
      ..promptStopReason = AcpStopReason.refusal;
    ScaffoldMessenger.of(tester.element(pill)).clearSnackBars();
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Change fusion tier'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Standard').last);
    await tester.pumpAndSettle();
    expect(find.text('Could not change fusion tier.'), findsOneWidget);
    expect(
      find.descendant(of: pill, matching: find.text('High')),
      findsOneWidget,
    );
    expect(manager.sentPrompts.map((prompt) => prompt.single), [
      isA<AcpTextContent>().having((c) => c.text, 'text', '/model fusion high'),
      isA<AcpTextContent>().having((c) => c.text, 'text', '/model fusion max'),
      isA<AcpTextContent>().having(
        (c) => c.text,
        'text',
        '/model fusion standard',
      ),
    ]);

    // During a turn the command would wait behind it, so the pill is off.
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          manager.state.sessions.single.copyWith(
            promptStatus: AcpPromptStatus.streaming,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    ScaffoldMessenger.of(tester.element(pill)).clearSnackBars();
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Change fusion tier'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Max'), findsNothing);
  });

  testWidgets('permission pill preserves provider-supported modes', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          configOptions: const [
            AcpSelectConfigOption(
              id: 'approval-mode',
              name: 'Approval mode',
              category: 'permission',
              currentValue: 'ask',
              options: [
                AcpConfigValue(value: 'ask', name: 'Ask'),
                AcpConfigValue(value: 'auto', name: 'YOLO'),
                AcpConfigValue(value: 'plan', name: 'Plan only'),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager, embedded: true));
    await tester.pumpAndSettle();

    expect(find.text('Ask'), findsOneWidget);
    expect(find.text('Permission'), findsNothing);
    await _openComposer(tester);
    await tester.tap(findTooltip('Change permission'));
    await tester.pumpAndSettle();
    expect(find.text('Permission'), findsOneWidget);
    expect(find.text('YOLO'), findsOneWidget);
    expect(find.text('Plan only'), findsOneWidget);
    await tester.tap(find.text('Plan only'));
    await tester.pumpAndSettle();
    expect(manager.configOptionSets, contains(('approval-mode', 'plan')));
  });

  testWidgets(
    'permission pill matches other pills and stays right of effort in YOLO mode',
    (tester) async {
      const baseOptions = <AcpSessionConfigOption>[
        AcpSelectConfigOption(
          id: 'model',
          name: 'Model',
          currentValue: 'sonnet',
          category: 'model',
          options: [
            AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
            AcpConfigValue(value: 'opus', name: 'Opus'),
          ],
        ),
        AcpSelectConfigOption(
          id: 'effort',
          name: 'Effort',
          currentValue: 'high',
          category: 'thought',
          options: [
            AcpConfigValue(value: 'medium', name: 'Medium'),
            AcpConfigValue(value: 'high', name: 'High'),
          ],
        ),
      ];
      final sessions = [
        fakeAcpSession(configOptions: baseOptions)
            .copyWith(autoApprovePermissions: true),
        fakeAcpSession(
          configOptions: const [
            ...baseOptions,
            AcpSelectConfigOption(
              id: 'approval-mode',
              name: 'Approval mode',
              category: 'permission',
              currentValue: 'auto',
              options: [
                AcpConfigValue(value: 'ask', name: 'Ask'),
                AcpConfigValue(value: 'auto', name: 'YOLO'),
              ],
            ),
          ],
        ),
      ];
      for (final theme in [FluttyTheme.light, FluttyTheme.dark]) {
        for (final session in sessions) {
          await tester.pumpWidget(
            _wrap(
              FakeAcpSessionManager(sessions: [session]),
              embedded: true,
              theme: theme,
            ),
          );
          await tester.pumpAndSettle();

          final modelPill = find.byKey(
            const ValueKey('acp-quick-selector-pill-Model'),
          );
          final effortPill = find.byKey(
            const ValueKey('acp-quick-selector-pill-Effort'),
          );
          final permissionPill = find.byKey(
            const ValueKey('acp-quick-selector-pill-Permission'),
          );

          expect(
            tester.getTopLeft(modelPill).dx,
            lessThan(tester.getTopLeft(effortPill).dx),
          );
          expect(
            tester.getTopLeft(effortPill).dx,
            lessThan(tester.getTopLeft(permissionPill).dx),
          );

          final modelDecoration =
              tester.widget<Ink>(modelPill).decoration! as BoxDecoration;
          final permissionDecoration =
              tester.widget<Ink>(permissionPill).decoration! as BoxDecoration;
          expect(permissionDecoration.color, modelDecoration.color);
          expect(permissionDecoration.border, modelDecoration.border);

          expect(
            tester.widget<Text>(find.text('permission')).style?.color,
            tester.widget<Text>(find.text('model')).style?.color,
          );
          expect(
            tester.widget<Text>(find.text('YOLO')).style?.color,
            tester.widget<Text>(find.text('Sonnet')).style?.color,
          );
          final modelChevron = tester.widget<Icon>(
            find.descendant(of: modelPill, matching: find.byType(Icon)),
          );
          final permissionChevron = tester.widget<Icon>(
            find.descendant(of: permissionPill, matching: find.byType(Icon)),
          );
          expect(permissionChevron.color, modelChevron.color);
        }
      }
    },
  );

  testWidgets('standalone pills respect SafeArea and default/off stays Mode', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          configOptions: const [
            AcpSelectConfigOption(
              id: 'interaction-mode',
              name: 'Mode',
              currentValue: 'default',
              category: 'mode',
              options: [
                AcpConfigValue(value: 'default', name: 'Default'),
                AcpConfigValue(value: 'off', name: 'Off'),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(
      _wrap(manager, mediaPadding: const EdgeInsets.only(bottom: 34)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Default'), findsOneWidget);
    expect(findTooltip('Change mode'), findsOneWidget);
    expect(findTooltip('Change effort'), findsNothing);
    final pillSafeAreas = tester
        .widgetList<SafeArea>(
          find.ancestor(
            of: find.text('Default'),
            matching: find.byType(SafeArea),
          ),
        )
        .where((safeArea) => safeArea.bottom);
    expect(pillSafeAreas, isNotEmpty);
  });

  testWidgets(
    'a trimmed Copilot view loads the remote PNG for preview and zoom',
    (tester) async {
      const path = '/tmp/capture #1.png';
      final png = buildTestPng(80, 40);
      final data = base64Encode([...png, ...List<int>.filled(2048, 0)]);
      final history =
          AcpTimelineBuilder(
            limits: const AcpTimelineLimits(maxEntryBytes: 1024),
          )..apply(
            AcpToolCallUpdate(
              toolCallId: 'view',
              isInitial: true,
              title: 'Viewing capture',
              toolKind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              locations: const [AcpToolLocation(path: path)],
              rawInput: const {'path': 'capture #1.png'},
              rawOutput: {
                'content': [
                  {'type': 'image', 'mimeType': 'image/png', 'data': data},
                ],
              },
            ),
          );
      final timeline = history.snapshot();
      expect(timeline.overflowed, isTrue);
      expect(
        jsonEncode((timeline.entries.single as AcpToolCallEntry).rawOutput),
        isNot(contains('"data"')),
      );
      final sftp = MockSftpClient();
      final file = MockSftpFile();
      when(() => sftp.stat(path))
          .thenAnswer((_) async => SftpFileAttrs(size: png.length));
      when(() => sftp.open(path)).thenAnswer((_) async => file);
      when(file.stat).thenAnswer((_) async => SftpFileAttrs(size: png.length));
      when(() => file.read(length: png.length))
          .thenAnswer((_) => Stream.value(png));
      when(file.close).thenAnswer((_) async {});

      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [fakeAcpSession(timeline: timeline)]),
          hasActiveSshSession: true,
          sftpClient: sftp,
        ),
      );
      await tester.pumpAndSettle();
      final preview = find.byType(AcpInlineImage);
      expect(
        find.descendant(of: preview, matching: find.byType(Image)),
        findsOneWidget,
      );
      verify(file.close).called(1);
      await tester.tap(preview);
      await tester.pumpAndSettle();
      expect(find.text('capture #1.png'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ImageViewerScreen),
          matching: find.byType(Image),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'a Codex view_image resource link loads the viewed image for preview and zoom',
    (tester) async {
      const path = '/tmp/viewed #1.png';
      final png = buildTestPng(80, 40);
      final timeline = AcpTimeline(
        entries: [
          AcpToolCallEntry(
            toolCallId: 'view-image-1',
            order: 0,
            name: 'view_image',
            title: 'View Image $path',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: path)],
            rawInput: const {'path': path},
            content: const [
              AcpToolContentBlock(
                content: AcpResourceLinkContent(name: path, uri: path),
              ),
            ],
          ),
        ],
      );
      final sftp = MockSftpClient();
      final file = MockSftpFile();
      when(() => sftp.stat(path))
          .thenAnswer((_) async => SftpFileAttrs(size: png.length));
      when(() => sftp.open(path)).thenAnswer((_) async => file);
      when(file.stat).thenAnswer((_) async => SftpFileAttrs(size: png.length));
      when(() => file.read(length: png.length))
          .thenAnswer((_) => Stream.value(png));
      when(file.close).thenAnswer((_) async {});

      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [fakeAcpSession(timeline: timeline)]),
          hasActiveSshSession: true,
          sftpClient: sftp,
        ),
      );
      await tester.pumpAndSettle();

      final preview = find.byType(AcpInlineImage);
      expect(
        find.descendant(of: preview, matching: find.byType(Image)),
        findsOneWidget,
      );
      verify(() => sftp.open(path)).called(1);
      await tester.tap(preview);
      await tester.pumpAndSettle();
      expect(find.text('viewed #1.png'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ImageViewerScreen),
          matching: find.byType(Image),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('opens an inline image at source resolution for zooming', (
    tester,
  ) async {
    // A 2048 × 128 PNG with alternating black and white pixel columns.
    const png =
        'iVBORw0KGgoAAAANSUhEUgAACAAAAACAAQAAAAC3g7QiAAAAqklEQVR42u3QMQEA'
        'AAwCIEvav4oxdgwikD4XAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAg'
        'QIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAA'
        'AQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIECBAgQIAAAQIE'
        'CBAgQIAAAQIECBAg4N4AiUCCd8XMcIUAAAAASUVORK5CYII=';
    final session = fakeAcpSession(
      timeline: AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: const [AcpImageContent(data: png, mimeType: 'image/png')],
          ),
        ],
      ),
    );
    await tester.pumpWidget(_wrap(FakeAcpSessionManager(sessions: [session])));
    await tester.pumpAndSettle();

    expect(find.byType(Image), findsOneWidget);
    final preview =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(preview.width, kAcpDefaultImageDecodeDimension);
    final inlineImage = tester.widget<AcpInlineImage>(
      find.byType(AcpInlineImage),
    );
    inlineImage.onTap!(inlineImage.image);
    await tester.pumpAndSettle();

    // The same viewer as SFTP image previews.
    expect(find.byType(ImageViewerScreen), findsOneWidget);
    expect(find.byType(ZoomableImageViewer), findsOneWidget);
    expect(find.text('Image'), findsOneWidget);
    // Dark chrome: the title must render white even though the app theme
    // gives app bar titles their own color.
    final title = tester.renderObject<RenderParagraph>(find.text('Image'));
    expect(title.text.style?.color, Colors.white);
    final viewerImage = tester
        .widgetList<AcpInlineImage>(find.byType(AcpInlineImage))
        .last;
    expect(viewerImage.showFrame, isFalse);
    final viewerSize = tester.getSize(
      find.byKey(const ValueKey('image-viewer')),
    );
    expect(viewerSize.width, greaterThan(0));
    expect(viewerSize.height, greaterThan(0));
    expect(viewerImage.maxWidth, viewerSize.width);
    expect(viewerImage.maxHeight, viewerSize.height);
    final zoomImage = tester.widget<Image>(
      find.descendant(
        of: find.byType(ZoomableImageViewer),
        matching: find.byType(Image),
      ),
    );
    final zoomDecode = zoomImage.image as ResizeImage;
    expect((zoomDecode.width, zoomDecode.height), (2048, 128));
  });

  for (final viewer in [false, true]) {
    testWidgets(
      viewer
          ? 'the full-screen image keeps loading if its chat is removed'
          : 'removing a chat stops its remote image download',
      (tester) async {
        const path = '/tmp/preview.png';
        final png = buildTestPng(80, 40);
        final ready = Completer<void>();
        var askedForMore = false;
        Stream<Uint8List> chunks() async* {
          await ready.future;
          yield png;
          askedForMore = true;
        }

        final sftp = MockSftpClient();
        final file = MockSftpFile();
        when(() => sftp.stat(path))
            .thenAnswer((_) async => SftpFileAttrs(size: png.length));
        when(() => sftp.open(path)).thenAnswer((_) async => file);
        when(file.stat)
            .thenAnswer((_) async => SftpFileAttrs(size: png.length));
        when(() => file.read(length: png.length)).thenAnswer((_) => chunks());
        when(file.close).thenAnswer((_) async {});
        final session = fakeAcpSession(
          timeline: AcpTimeline(
            entries: [
              AcpMessageEntry(
                role: AcpMessageRole.user,
                order: 0,
                content: const [
                  AcpImageContent(data: '', mimeType: 'image/png', uri: path),
                ],
              ),
            ],
          ),
        );
        final manager = FakeAcpSessionManager(sessions: [session]);
        Widget host({required bool showChat}) => _wrap(
          manager,
          embedded: true,
          showChat: showChat,
          hasActiveSshSession: true,
          sftpClient: sftp,
        );
        await tester.pumpWidget(host(showChat: true));
        await tester.pump();
        verify(() => file.read(length: png.length)).called(1);
        if (viewer) {
          await tester.tap(find.byType(AcpInlineImage));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byType(ImageViewerScreen), findsOneWidget);
        }
        await tester.pumpWidget(host(showChat: false));
        expect(find.byType(AgentChatScreen, skipOffstage: false), findsNothing);
        ready.complete();
        await tester.pumpAndSettle();
        expect(askedForMore, viewer);
        verify(() => sftp.open(path)).called(1);
        verify(file.close).called(1);
        verifyNever(sftp.close);
        if (viewer) {
          expect(
            find.descendant(
              of: find.byType(ImageViewerScreen),
              matching: find.byType(Image),
            ),
            findsOneWidget,
          );
        }
      },
    );
  }

  testWidgets('file image URI preserves a literal colon suffix over SFTP', (
    tester,
  ) async {
    const path = '/tmp/screen #1.png:42';
    const uri = 'file:///tmp/screen%20%231.png:42';
    final png = buildTestPng(80, 40);
    final sftp = MockSftpClient();
    final file = MockSftpFile();
    when(() => sftp.stat(path))
        .thenAnswer((_) async => SftpFileAttrs(size: png.length));
    when(() => sftp.open(path)).thenAnswer((_) async => file);
    when(file.stat).thenAnswer((_) async => SftpFileAttrs(size: png.length));
    when(() => file.read(length: png.length))
        .thenAnswer((_) => Stream.value(png));
    when(file.close).thenAnswer((_) async {});
    final session = fakeAcpSession(
      timeline: AcpTimeline(
        entries: [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 0,
            content: const [
              AcpImageContent(data: '', mimeType: 'image/png', uri: uri),
            ],
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [session]),
        hasActiveSshSession: true,
        sftpClient: sftp,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AcpInlineImage),
        matching: find.byType(Image),
      ),
      findsOneWidget,
    );
    verify(() => sftp.open(path)).called(1);
  });

  testWidgets('session rail filters hidden history and keeps open chats', (
    tester,
  ) async {
    final now = DateTime(2026);
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(title: 'Active conversation')],
      recents: [
        for (final provider in [
          AcpBuiltinProviderIds.copilotCli,
          AcpBuiltinProviderIds.codex,
        ])
          AcpRecentSessionRef(
            hostId: 1,
            providerId: provider,
            bridgeId: 'old-bridge',
            acpSessionId: 'old-session',
            title: 'Recent $provider',
            createdAt: now,
            lastActivityAt: now,
          ),
      ],
    );
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1100, 800));
    await tester.pumpWidget(
      _wrap(
        manager,
        size: const Size(1100, 800),
        overrides: [
          settingsServiceProvider.overrideWithValue(
            MemorySettingsService({
              SettingKeys.hiddenAgentTools: '{"1":["copilotCli"]}',
            }),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Active conversation'), findsWidgets);
    expect(
      find.text('Recent ${AcpBuiltinProviderIds.copilotCli}'),
      findsNothing,
    );
    expect(find.text('Recent ${AcpBuiltinProviderIds.codex}'), findsOneWidget);
  });

  testWidgets('renders a persistent session rail on wide layouts', (
    tester,
  ) async {
    final session = fakeAcpSession();
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1100, 800));
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [session]),
        size: const Size(1100, 800),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(AgentChatScreen)).width, 1100);
    expect(tester.takeException(), isNull);

    expect(find.text('sessions'), findsOneWidget);
    expect(find.text('ready when you are'), findsOneWidget);
  });

  group('reading column', () {
    /// The transcript's content column, from the thread's padding.
    Rect transcriptColumn(WidgetTester tester) {
      final viewport = tester.getRect(find.byType(CustomScrollView));
      final padding = tester
          .widget<SliverPadding>(
            find.descendant(
              of: find.byType(AcpMessageThread),
              matching: find.byType(SliverPadding),
            ),
          )
          .padding
          .resolve(TextDirection.ltr);
      return Rect.fromLTRB(
        viewport.left + padding.left,
        viewport.top,
        viewport.right - padding.right,
        viewport.bottom,
      );
    }

    Rect composer(WidgetTester tester) =>
        tester.getRect(find.byKey(const ValueKey('acp-composer-surface')));

    for (final (size, embedded) in [
      (const Size(1200, 800), true),
      (const Size(1366, 1024), false),
    ]) {
      testWidgets(
        'a ${size.width.toInt()} pt chat reads in a centred column the '
        'composer shares',
        (tester) async {
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await tester.binding.setSurfaceSize(size);
          final session = fakeAcpSession(
            timeline: fakeAcpTimeline('Hello from the agent'),
          );
          // At 8 pt the test font's 1 em characters give a measure narrower
          // than either window.
          await tester.pumpWidget(
            _wrap(
              FakeAcpSessionManager(sessions: [session]),
              size: size,
              embedded: embedded,
              preferredFontSize: 8,
            ),
          );
          await tester.pumpAndSettle();

          final context = tester.element(find.byType(AcpMessageThread));
          final letterSpacing =
              Theme.of(context).textTheme.bodyMedium?.letterSpacing ?? 0;
          final measure = acpReadingMeasure(context);
          // 100 characters of 15 pt prose, zoomed from 14 pt to 8 pt. Linux
          // snaps each glyph's advance to 1/16 pt.
          expect(
            measure,
            closeTo(
              kAcpReadingMeasureCharacters * (15 * 8 / 14 + letterSpacing),
              kAcpReadingMeasureCharacters / 16,
            ),
          );

          final viewport = tester.getRect(find.byType(CustomScrollView));
          final column = transcriptColumn(tester);
          expect(column.width, closeTo(measure, 0.01));
          expect(
            column.left - viewport.left,
            closeTo(viewport.right - column.right, 0.01),
          );
          expect(column.left - viewport.left, greaterThan(12));
          // The scroll view still spans the pane.
          expect(viewport.width, greaterThan(measure + 100));

          // The composer's box shares the column's edges with the tool cards
          // above it, as on a phone.
          expect(composer(tester).left, closeTo(column.left, 0.01));
          expect(composer(tester).right, closeTo(column.right, 0.01));
          expect(tester.takeException(), isNull);
        },
      );
    }

    testWidgets('a phone keeps the full-width transcript and composer', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(390, 800));
      final session = fakeAcpSession(
        timeline: fakeAcpTimeline('Hello from the agent'),
      );
      await tester.pumpWidget(
        _wrap(FakeAcpSessionManager(sessions: [session]), embedded: true),
      );
      await tester.pumpAndSettle();

      final column = transcriptColumn(tester);
      expect(column.left, 12);
      expect(column.right, 378);
      expect(composer(tester).left, 12);
      expect(composer(tester).right, 378);
    });

    testWidgets(
      'floating unread pill, inline activity bar, and concentric composer '
      'capsule align cleanly',
      (tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(const Size(427, 800));
        final key = fakeAcpKey();
        final source = Object();
        final registry = AcpLastSeenRegistry();
        final seen = [
          AcpMessageEntry(
            role: AcpMessageRole.user,
            order: 1,
            content: const [AcpTextContent('Check alignment')],
          ),
          AcpMessageEntry(
            role: AcpMessageRole.agent,
            order: 2,
            content: const [AcpTextContent('Inspecting layout metrics.')],
          ),
        ];
        final firstManager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: key,
              promptStatus: AcpPromptStatus.streaming,
              timeline: AcpTimeline(source: source, entries: seen),
            ),
          ],
        );
        addTearDown(firstManager.dispose);
        await tester.pumpWidget(
          _wrap(
            firstManager,
            size: const Size(427, 800),
            embedded: true,
            connectOnMount: false,
            overrides: [
              acpLastSeenRegistryProvider.overrideWithValue(registry),
            ],
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        // Unmount to persist the last-seen anchor, then return with enough
        // unread content to push the divider above the viewport plus a live
        // tool so both the top pill and inline activity bar are shown.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));

        final secondManager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: key,
              promptStatus: AcpPromptStatus.streaming,
              timeline: AcpTimeline(
                source: source,
                entries: [
                  ...seen,
                  for (var i = 3; i < 20; i++)
                    AcpMessageEntry(
                      role: AcpMessageRole.agent,
                      order: i,
                      content: [
                        AcpTextContent(
                          'New reply $i while away.\n\nExtra detail paragraph.',
                        ),
                      ],
                    ),
                ],
              ),
            ).copyWith(
              liveTools: {
                'run-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'pending',
                  title: 'Run tests',
                ),
              },
            ),
          ],
        );
        addTearDown(secondManager.dispose);
        await tester.pumpWidget(
          _wrap(
            secondManager,
            size: const Size(427, 800),
            embedded: true,
            connectOnMount: false,
            overrides: [
              acpLastSeenRegistryProvider.overrideWithValue(registry),
            ],
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        final thread = tester.getRect(find.byType(AcpMessageThread));
        final unread = tester.getRect(
          find.byKey(const ValueKey('acp-unread-digest-surface')),
        );
        final activity = tester.getRect(find.byType(AcpOngoingActivityBar));
        final comp = composer(tester);

        // Unread digest floats centered near the top of the transcript, clear
        // of the bottom dock.
        expect(unread.top, greaterThanOrEqualTo(thread.top));
        expect(unread.bottom, lessThan(thread.top + 120));
        expect(unread.center.dx, closeTo(427 / 2, 1.0));
        expect(unread.left, greaterThanOrEqualTo(12));
        expect(unread.right, lessThanOrEqualTo(415));

        expect(activity.left, closeTo(12, 0.01));
        expect(activity.right, closeTo(415, 0.01));
        expect(comp.left, closeTo(activity.left, 0.01));
        expect(comp.right, closeTo(activity.right, 0.01));
        expect(comp.top - activity.bottom, closeTo(6, 0.01));

        final addCircle = tester.getRect(
          find.byKey(const ValueKey('acp-add-button-visual')),
        );
        final primaryCircle = tester.getRect(
          find
              .descendant(
                of: find.byKey(const ValueKey('acp-primary-button-visual')),
                matching: find.byType(Material),
              )
              .first,
        );
        final verticalInset = addCircle.top - comp.top;
        expect(addCircle.size, const Size.square(38));
        expect(primaryCircle.size, const Size.square(38));
        expect(addCircle.left - comp.left, closeTo(verticalInset, 0.01));
        expect(comp.right - primaryCircle.right, closeTo(verticalInset, 0.01));
        expect(comp.bottom - addCircle.bottom, closeTo(verticalInset, 0.01));
        expect(
          comp.bottom - primaryCircle.bottom,
          closeTo(verticalInset, 0.01),
        );
      },
    );

    testWidgets(
      'hosts ongoing activity in the bottom bar chip and opens a live sheet '
      'on tap',
      (tester) async {
        final key = fakeAcpKey();
        final actions = AcpChatActionsController();
        addTearDown(actions.dispose);
        final initialSession =
            fakeAcpSession(
              key: key,
              promptStatus: AcpPromptStatus.streaming,
            ).copyWith(
              liveTools: {
                'run-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'pending',
                  title: 'Run tests',
                ),
              },
            );
        final manager = FakeAcpSessionManager(sessions: [initialSession]);
        addTearDown(manager.dispose);

        Widget buildHost({required bool showChat}) => _wrap(
          manager,
          size: const Size(427, 800),
          embedded: true,
          showChat: showChat,
          connectOnMount: false,
          chatActions: actions,
          hostsActivityInBottomBar: true,
        );

        await tester.pumpWidget(
          Column(
            children: [
              Expanded(child: buildHost(showChat: true)),
              Directionality(
                textDirection: TextDirection.ltr,
                child: ValueListenableBuilder<AcpChatActivityChip?>(
                  valueListenable: actions.activityChip,
                  builder: (_, chip, _) => Text(chip?.label ?? 'no-chip'),
                ),
              ),
            ],
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byType(AcpOngoingActivityBar), findsNothing);
        final chip = actions.activityChip.value;
        expect(chip, isNotNull);
        expect(chip!.label, '1 queued');

        chip.onTap();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AcpOngoingActivityList), findsOneWidget);
        expect(find.text('Run tests'), findsOneWidget);

        // Session updates refresh the open sheet live.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              initialSession.copyWith(
                liveTools: {
                  'run-2': AcpLiveTool(
                    sessionId: key.acpSessionId,
                    status: 'in_progress',
                    title: 'Build release',
                  ),
                },
              ),
            ],
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Run tests'), findsNothing);
        expect(find.text('Build release'), findsOneWidget);
        expect(find.text('1 running'), findsOneWidget);

        // Clearing all activity switches the open sheet to its empty state.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              initialSession.copyWith(
                promptStatus: AcpPromptStatus.idle,
                liveTools: const {},
              ),
            ],
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('No ongoing activity'), findsOneWidget);

        // Restore live activity, then unmount the chat while the sheet is
        // still open to verify the sheet route is removed cleanly and detach
        // clears the chip without triggering locked-tree errors.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              initialSession.copyWith(
                liveTools: {
                  'run-3': AcpLiveTool(
                    sessionId: key.acpSessionId,
                    status: 'in_progress',
                    title: 'Deploy check',
                  ),
                },
              ),
            ],
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Deploy check'), findsOneWidget);

        await tester.pumpWidget(
          Column(
            children: [
              Expanded(child: buildHost(showChat: false)),
              Directionality(
                textDirection: TextDirection.ltr,
                child: ValueListenableBuilder<AcpChatActivityChip?>(
                  valueListenable: actions.activityChip,
                  builder: (_, value, _) => Text(value?.label ?? 'no-chip'),
                ),
              ),
            ],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
        expect(find.byType(AcpOngoingActivityList), findsNothing);
        expect(find.text('Deploy check'), findsNothing);
        expect(actions.activityChip.value, isNull);
        expect(find.text('no-chip'), findsOneWidget);
      },
    );

    testWidgets(
      'bounds multiline scheduled prompts in the ongoing activity sheet',
      (tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(const Size(375, 667));
        final key = fakeAcpKey();
        final actions = AcpChatActionsController();
        addTearDown(actions.dispose);
        final multilinePrompt = List.generate(
          40,
          (i) => 'Line ${i + 1} of scheduled wakeup',
        ).join('\n');
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(key: key).copyWith(
              backgroundWork: AcpBackgroundWork(
                watches: {
                  'sched-1': AcpLiveBackgroundWatch(
                    sessionId: key.acpSessionId,
                    taskId: 'sched-1',
                    startedAt: DateTime(2026),
                    kind: AcpBackgroundWatchKind.schedule,
                    description: multilinePrompt,
                  ),
                },
              ),
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(
            manager,
            size: const Size(375, 667),
            embedded: true,
            connectOnMount: false,
            chatActions: actions,
            hostsActivityInBottomBar: true,
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        final chip = actions.activityChip.value;
        expect(chip, isNotNull);
        chip!.onTap();
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final list = find.byType(AcpOngoingActivityList);
        expect(list, findsOneWidget);
        final listRect = tester.getRect(list);
        expect(listRect.top, greaterThan(0));
        expect(listRect.bottom, lessThanOrEqualTo(667));
        expect(listRect.height, greaterThan(40));

        // Transitioning to the empty state at a large text scale wraps cleanly
        // without overflowing the narrow sheet row.
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.platformDispatcher.textScaleFactorTestValue = 2.5;
        await tester.binding.setSurfaceSize(const Size(320, 667));
        manager.emit(
          AcpSessionManagerState(sessions: [fakeAcpSession(key: key)]),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('No ongoing activity'), findsOneWidget);
      },
    );

    const longModel = 'Claude Sonnet 4.5 (1M context)';
    AcpSessionState modelSession({bool morePills = false, String? mode}) =>
        fakeAcpSession(
          modelState: const AcpModelState(
            currentModelId: 'sonnet',
            availableModels: [
              AcpModelInfo(id: 'sonnet', name: longModel),
              AcpModelInfo(id: 'haiku', name: 'Haiku'),
            ],
          ),
          modeState: mode != null
              ? AcpSessionModeState(
                  currentModeId: 'mode',
                  availableModes: [
                    AcpSessionMode(id: 'mode', name: mode),
                    const AcpSessionMode(id: 'ask', name: 'Ask'),
                  ],
                )
              : morePills
              ? const AcpSessionModeState(
                  currentModeId: 'agent',
                  availableModes: [
                    AcpSessionMode(id: 'agent', name: 'Agent'),
                    AcpSessionMode(id: 'plan', name: 'Plan'),
                  ],
                )
              : null,
        );

    testWidgets('the model label grows into room the pill row has', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(951, 669));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [modelSession()]),
          size: const Size(951, 669),
          embedded: true,
          preferredFontSize: 8,
        ),
      );
      await tester.pumpAndSettle();

      final label = tester.widget<Text>(find.text(longModel));
      final full = (TextPainter(
        text: TextSpan(text: longModel, style: label.style),
        textDirection: TextDirection.ltr,
      )..layout()).width;
      expect(full, greaterThan(110));
      expect(tester.getSize(find.text(longModel)).width, closeTo(full, 0.01));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a label just over 110 pt leaves the model label the rest of '
        'the room', (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1366, 1024));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [modelSession(mode: 'Plan review')]),
          size: const Size(1366, 1024),
          embedded: true,
          preferredFontSize: 8,
        ),
      );
      await tester.pumpAndSettle();

      double fullWidth(String text) {
        final label = tester.widget<Text>(find.text(text));
        return (TextPainter(
          text: TextSpan(text: text, style: label.style),
          textDirection: TextDirection.ltr,
        )..layout()).width;
      }

      // The row has room for both in full, but not for an even split of
      // what is left: the mode label needs far less than half.
      expect(fullWidth('Plan review'), greaterThan(110));
      for (final text in ['Plan review', longModel]) {
        expect(
          tester.getSize(find.text(text)).width,
          closeTo(fullWidth(text), 0.01),
          reason: text,
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('the model label stops at 110 pt in a full pill row', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(390, 800));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [modelSession(morePills: true)]),
          embedded: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.getSize(find.text(longModel)).width, 110);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a light pill row whose labels share the room fits exactly', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var checked = 0;
      // Widths at which the model label grows past 110 pt but not to full.
      for (var width = 440.0; width <= 760; width += 20) {
        final size = Size(width, 800);
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          _wrap(
            FakeAcpSessionManager(sessions: [modelSession(morePills: true)]),
            size: size,
            embedded: true,
          ),
        );
        await tester.pumpAndSettle();
        final context = tester.element(find.text(longModel));
        expect(Theme.of(context).brightness, Brightness.light);
        final label = tester.widget<Text>(find.text(longModel));
        final full = (TextPainter(
          text: TextSpan(
            text: longModel,
            style: DefaultTextStyle.of(context).style.merge(label.style),
          ),
          textDirection: TextDirection.ltr,
        )..layout()).width;
        final shown = tester.getSize(find.text(longModel)).width;
        if (shown <= 110.5 || shown >= full - 0.5) continue;
        checked++;
        final row = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('acp-composer-controls')),
            matching: find.byType(Scrollable),
          ),
        );
        expect(
          row.position.maxScrollExtent,
          closeTo(0, 0.5),
          reason: 'the pills fill a $width pt row without overflowing it',
        );
      }
      expect(checked, greaterThan(0));
    });

    testWidgets('a pill row wider than its box fades where it scrolls', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(390, 800));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [modelSession(morePills: true)]),
          embedded: true,
        ),
      );
      await tester.pumpAndSettle();

      final row = find.descendant(
        of: find.byKey(const ValueKey('acp-composer-controls')),
        matching: find.byType(ListView),
      );
      ScrollEdgeFadeState fade() =>
          tester.state<ScrollEdgeFadeState>(find.byType(ScrollEdgeFade));
      expect((fade().fadesStart, fade().fadesEnd), (false, true));

      await _openComposer(tester);
      await tester.drag(row, const Offset(-60, 0));
      await tester.pumpAndSettle();
      expect((fade().fadesStart, fade().fadesEnd), (true, true));

      await tester.drag(row, const Offset(-2000, 0));
      await tester.pumpAndSettle();
      expect((fade().fadesStart, fade().fadesEnd), (true, false));
      expect(tester.takeException(), isNull);
    });

    testWidgets('a pill row that fits does not fade', (tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(951, 669));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [modelSession()]),
          size: const Size(951, 669),
          embedded: true,
          preferredFontSize: 8,
        ),
      );
      await tester.pumpAndSettle();

      final fade = tester.state<ScrollEdgeFadeState>(
        find.byType(ScrollEdgeFade),
      );
      expect((fade.fadesStart, fade.fadesEnd), (false, false));
    });
  });

  testWidgets('shows inline recovery when a live session fails', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(status: AcpConnectionStatus.failed)],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(find.text('agent connection failed'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Reconnect'), findsOneWidget);
  });

  testWidgets('externally owned reconnect does not launch a duplicate', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager();
    await tester.pumpWidget(
      _wrap(manager, embedded: true, connectOnMount: false),
    );
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(manager.reconnects, isEmpty);
  });

  testWidgets('adopts the replacement bridge key after resuming an expired '
      'bridge', (tester) async {
    final oldKey = fakeAcpKey(bridgeId: 'expired-bridge');
    final resumedKey = fakeAcpKey(bridgeId: 'replacement-bridge');
    final now = DateTime(2026);
    final resumedSession = fakeAcpSession(
      key: resumedKey,
      timeline: fakeAcpTimeline('Recovered session'),
    );
    final manager =
        FakeAcpSessionManager(
            recents: [
              AcpRecentSessionRef(
                hostId: oldKey.hostId,
                providerId: oldKey.providerId,
                bridgeId: oldKey.bridgeId,
                acpSessionId: oldKey.acpSessionId,
                cwd: '/repo',
                createdAt: now,
                lastActivityAt: now,
              ),
            ],
          )
          ..reconnectSessionResult = AcpSessionLaunchStarted(resumedKey)
          ..reconnectSessionState = resumedSession;

    await tester.pumpWidget(
      _wrap(manager, routeKey: oldKey, hasActiveSshSession: true),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Recovered session'), findsOneWidget);
    expect(find.byType(AcpComposer), findsOneWidget);
    expect(find.text('Reconnect'), findsNothing);
    // Registered as on screen under the key it shows now.
    final openChats = ProviderScope.containerOf(
      tester.element(find.byType(AgentChatScreen)),
    ).read(acpOpenChatsProvider);
    expect(openChats.contains(resumedKey), isTrue);
    expect(openChats.contains(oldKey), isFalse);
    expect(manager.selected, contains(resumedKey.value));
    expect(manager.selected, isNot(contains(oldKey.value)));
    expect(manager.reconnects, hasLength(1));
    expect(manager.reconnects.single.bridgeId, oldKey.bridgeId);
  });

  testWidgets('an approval for a session still loading is named for that '
      'session and takes no title from this transcript', (tester) async {
    final key = fakeAcpKey();
    AcpSessionState open({List<AcpPendingPermission> pending = const []}) =>
        fakeAcpSession(
          key: key,
          capabilities: const AcpAgentCapabilities(loadSession: true),
          pendingPermissions: pending,
          timeline: AcpTimeline(
            entries: [
              AcpToolCallEntry(
                toolCallId: 'tool-1',
                order: 0,
                title: 'Delete the build folder',
              ),
            ],
          ),
        );
    final manager = FakeAcpSessionManager(sessions: [open()])
      ..storedSessions = const [
        AcpSessionInfo(
          sessionId: 'stored-1',
          cwd: '/home/dev/project',
          title: 'Earlier work',
        ),
      ]
      ..resumeInPlaceGate = Completer<void>();
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Resume another session'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Earlier work'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    // The loading session asks for approval with a tool-call id this
    // transcript also uses.
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          open(
            pending: [
              AcpPendingPermission(
                requestKey: 'req-load',
                sessionId: 'stored-1',
                toolCallId: 'tool-1',
                options: const [
                  AcpPermissionOption(
                    id: 'allow-1',
                    name: 'Allow once',
                    kind: AcpPermissionOptionKind.allowOnce,
                  ),
                ],
                requestedAt: DateTime(2026),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final surface = find.byType(AcpPermissionSurface);
    expect(surface, findsOneWidget);
    expect(
      find.descendant(
        of: surface,
        matching: find.textContaining('Delete the build folder'),
      ),
      findsNothing,
    );
    expect(
      find.descendant(of: surface, matching: find.textContaining('Subagent')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: surface,
        matching: find.textContaining('Earlier work'),
      ),
      findsOneWidget,
    );

    manager.resumeInPlaceGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  });

  for (final replaced in [false, true]) {
    testWidgets('inbox reveals the exact pending card unless replaced '
        '(replaced: $replaced)', (tester) async {
      AcpPendingWrite write(int i, DateTime at) => AcpPendingWrite(
        requestKey: 'w-$i',
        sessionId: 'session-1',
        path: '/repo/file-$i',
        contentByteLength: 42,
        requestedAt: at,
      );
      final writes = [for (var i = 0; i < 6; i++) write(i, DateTime(2026))];
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(pendingWrites: writes)],
      );
      addTearDown(manager.dispose);
      final chat = _wrap(
        manager,
        embedded: true,
        initialRequest: AcpRequestFocus.write(
          replaced ? write(5, DateTime(2025)) : writes.last,
        ),
      );
      await tester.pumpWidget(TickerMode(enabled: false, child: chat));
      await tester.pump();
      await tester.pumpWidget(TickerMode(enabled: true, child: chat));
      await tester.pumpAndSettle();
      final target = find.text('Write to file-5');
      final panel = find
          .ancestor(
            of: find.byType(AcpPermissionSurface),
            matching: find.byType(SingleChildScrollView),
          )
          .first;
      expect(
        tester.getRect(panel).contains(tester.getCenter(target)),
        !replaced,
      );
    });
  }

  for (final embedded in [false, true]) {
    testWidgets(
      'Back dismisses permission More before chat search (embedded=$embedded)',
      (tester) async {
        tester.view
          ..physicalSize = const Size(430, 920)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              timeline: fakeAcpTimeline('First reply'),
              pendingPermissions: [
                AcpPendingPermission(
                  requestKey: 'req-1',
                  sessionId: 'session-1',
                  toolCallId: 'tool-1',
                  options: const [
                    AcpPermissionOption(
                      id: 'once',
                      name: 'Allow once',
                      kind: AcpPermissionOptionKind.allowOnce,
                    ),
                    AcpPermissionOption(
                      id: 'always',
                      name: 'Always allow',
                      kind: AcpPermissionOptionKind.allowAlways,
                    ),
                  ],
                  requestedAt: DateTime(2026),
                ),
              ],
            ),
          ],
        );
        addTearDown(manager.dispose);
        var terminalBacks = 0;
        final actions = AcpChatActionsController(parentHandlesBack: embedded);
        addTearDown(actions.dispose);
        await tester.pumpWidget(
          _wrap(
            manager,
            connectOnMount: false,
            embedded: embedded,
            chatActions: actions,
            onBlockedBack: embedded
                ? () {
                    if (!actions.dismissOverlay()) terminalBacks++;
                  }
                : null,
          ),
        );
        await tester.pumpAndSettle();
        if (embedded) {
          actions.openSearch();
        } else {
          await tester.tap(findTooltip('Search chat'));
        }
        await tester.pumpAndSettle();
        final search = find.byType(AcpTranscriptSearchBar);
        expect(search, findsOneWidget);
        await tester.tap(find.text('More'));
        await tester.pumpAndSettle();
        expect(find.text('Always allow'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Always allow'), findsNothing);
        expect(search, findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(search, findsNothing);
        expect(find.text('More'), findsOneWidget);
        expect(manager.permissionResponses, isEmpty);
        expect(terminalBacks, 0);
        if (embedded) {
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(terminalBacks, 1);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('surfaces a pending permission and resolves with the exact '
      'option id', (tester) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          pendingPermissions: [
            AcpPendingPermission(
              requestKey: 'req-1',
              sessionId: 'session-1',
              toolCallId: 'tool-1',
              options: const [
                AcpPermissionOption(
                  id: 'allow-1',
                  name: 'Allow once',
                  kind: AcpPermissionOptionKind.allowOnce,
                ),
              ],
              requestedAt: DateTime(2026),
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(find.byType(AcpPermissionSurface), findsOneWidget);
    expect(find.text('Allow once'), findsOneWidget);

    await tester.tap(find.text('Allow once'));
    await tester.pumpAndSettle();

    expect(manager.permissionResponses, [('req-1', 'allow-1')]);
  });

  testWidgets('pending write offers explicit in-chat content review', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          pendingWrites: [
            AcpPendingWrite(
              requestKey: 'write-1',
              sessionId: 'session-1',
              path: '/repo/lib/main.dart',
              contentByteLength: 18,
              requestedAt: DateTime(2026),
            ),
          ],
        ),
      ],
    )..pendingWriteContents['write-1'] = 'updated contents';
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(find.text('Write to main.dart'), findsOneWidget);
    expect(find.text('updated contents'), findsNothing);
    await tester.tap(find.text('Review changes'));
    await tester.pump();
    expect(find.text('updated contents'), findsOneWidget);
  });

  testWidgets('surfaces a pending elicitation beside permissions', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          pendingElicitations: [
            AcpSessionElicitation(
              requestKey: 's:elicit-1',
              requestedAt: DateTime(2026),
              request: AcpElicitationRequest.parse(
                const {
                  'sessionId': 'session-1',
                  'mode': 'form',
                  'message': 'Which strategy?',
                  'requestedSchema': {'type': 'object', 'properties': {}},
                },
                formSupported: true,
                urlSupported: true,
              ),
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(find.byType(AcpElicitationSurface), findsOneWidget);
    expect(find.text('Which strategy?'), findsOneWidget);
    expect(find.text('Copilot CLI'), findsWidgets);
    await tester.tap(find.text('Skip'));
    await tester.pumpAndSettle();
    expect(manager.declinedElicitations, ['s:elicit-1']);
  });

  testWidgets('says when the last pending question is withdrawn', (
    tester,
  ) async {
    final session = fakeAcpSession(
      pendingElicitations: [
        AcpSessionElicitation(
          requestKey: 's:elicit-1',
          requestedAt: DateTime(2026),
          request: AcpElicitationRequest.parse(
            const {
              'sessionId': 'session-1',
              'mode': 'form',
              'message': 'Which strategy?',
              'requestedSchema': {
                'type': 'object',
                'properties': {
                  'note': {'type': 'string', 'title': 'Note'},
                },
              },
            },
            formSupported: true,
            urlSupported: true,
          ),
        ),
      ],
    );
    final manager = FakeAcpSessionManager(sessions: [session]);
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Answer'));
    await tester.pumpAndSettle();

    // With nothing left pending, the panel has no height but stays mounted,
    // so the surface can still say what happened.
    manager.emit(
      AcpSessionManagerState(
        sessions: [session.copyWith(pendingElicitations: const [])],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Copilot CLI withdrew this request.'), findsOneWidget);
  });

  testWidgets('working tree changes quote a hunk into the draft', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
    addTearDown(manager.dispose);
    const file = GitChangedFile(
      path: 'lib/a.dart',
      group: GitChangeGroup.unstaged,
      kind: GitChangeKind.modified,
      counts: GitLineCounts(added: 1, removed: 1),
    );
    final service = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: DateTime(2026, 10, 9, 9),
          repositoryRoot: '/home/dev/project',
          files: const [file],
        ),
      ],
      diffs: {
        'lib/a.dart': GitFileDiff(
          headerLines: const [],
          hunks: [
            GitDiffHunk(header: '@@ -1 +1 @@', lines: const ['-old', '+new']),
          ],
          binary: false,
          truncated: false,
        ),
      },
    );
    await tester.pumpWidget(
      _wrap(
        manager,
        hasActiveSshSession: true,
        overrides: [
          gitWorkingTreeServiceFactoryProvider.overrideWithValue(
            (_) => service,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Working tree changes'));
    await tester.pumpAndSettle();

    expect(service.statusDirectories, ['/home/dev/project']);
    await tester.tap(find.text('a.dart'));
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Ask the agent about this hunk'));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(
      find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      ),
    );
    expect(
      field.controller!.text,
      startsWith('About this hunk in lib/a.dart (an unstaged change'),
    );
    expect(field.controller!.text, contains('-old\n+new'));
  });

  testWidgets('cancelling delete keeps the remote session', (tester) async {
    final key = fakeAcpKey();
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(key: key, capabilities: fakeAcpForkCapabilities()),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete session'));
    await tester.pumpAndSettle();

    expect(find.text('Delete session?'), findsOneWidget);
    expect(find.textContaining('cannot be undone'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(manager.deleted, isEmpty);
    expect(find.byType(AcpComposer), findsOneWidget);
  });

  group('side chat', () {
    Widget sideChatScreen(
      FakeAcpSessionManager manager, {
      bool embedded = false,
    }) => _wrap(
      manager,
      embedded: embedded,
      overrides: [
        settingsServiceProvider.overrideWithValue(MemorySettingsService()),
      ],
    );

    Finder draft() => find.descendant(
      of: find.byType(AcpComposer),
      matching: find.byType(TextField),
    );

    testWidgets('asks during a turn and sends follow-ups only to the side', (
      tester,
    ) async {
      final manager = _SideChatManager(
        fakeAcpSession(promptStatus: AcpPromptStatus.streaming),
      );
      await tester.pumpWidget(sideChatScreen(manager, embedded: true));
      await tester.pump();
      await tester.enterText(draft(), '/btw Why this approach?');
      await tester.pump();
      expect(findTooltip('Queue message'), findsNothing);
      await tester.tap(findTooltip('Ask in side chat'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text('Why this approach?'), findsOneWidget);
      expect(
        find.textContaining('A separate answer', findRichText: true),
        findsOneWidget,
      );
      expect(manager.sentPrompts, isEmpty);
      final prompts = manager.agent.paramsFor('session/prompt');
      final blocks = prompts.single['prompt']! as List;
      final prompt = (blocks.last as Map)['text'];
      expect(prompt, endsWith('Why this approach?'));
      expect(prompt, isNot(contains('/btw')));

      final field = find.widgetWithText(TextField, 'Ask a follow-up');
      await tester.enterText(field, 'And why now?');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('And why now?'), findsOneWidget);
      await tester.tap(findTooltip('Send side question'));
      await tester.pump();
      expect(manager.sideClosed, isFalse);
      expect(prompts, hasLength(2));
      expect(prompts.last['sessionId'], 'side-1');
      expect(manager.agent.paramsFor('session/new'), hasLength(1));
      await tester.tap(findTooltip('Close side chat'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(manager.sideClosed, isTrue);
      expect(manager.sentPrompts, isEmpty);
      expect(manager.stopped, isEmpty);
      expect(tester.widget<TextField>(draft()).controller!.text, isEmpty);
      expect(
        find.textContaining('A separate answer', findRichText: true),
        findsNothing,
      );
    });

    testWidgets('opening from the add menu keeps an unrelated draft', (
      tester,
    ) async {
      final manager = _SideChatManager(fakeAcpSession());
      await tester.pumpWidget(sideChatScreen(manager));
      await tester.pumpAndSettle();
      await tester.enterText(draft(), 'Main draft');
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Add to prompt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Side chat'));
      await tester.pumpAndSettle();
      expect(find.text('Ask a side question'), findsOneWidget);
      expect(manager.agent.methods, isEmpty);
      // A landscape keyboard leaves only 140 logical pixels for the sheet.
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(740, 360)
        ..viewInsets = const FakeViewPadding(bottom: 220);
      await tester.pumpAndSettle();
      expect(findTooltip('Send side question').hitTestable(), findsOneWidget);
      expect(findTooltip('Close side chat').hitTestable(), findsOneWidget);
      await tester.tap(findTooltip('Close side chat'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(draft()).controller!.text, 'Main draft');
      expect(manager.sentPrompts, isEmpty);
    });

    for (final providerFailure in [false, true]) {
      testWidgets(
        'a failed side launch keeps the draft and explains the failure (provider settings: $providerFailure)',
        (tester) async {
          final manager = _SideChatManager(fakeAcpSession())
            ..rejectProviders = providerFailure
            ..agent.failInitialize = !providerFailure;
          await tester.pumpWidget(sideChatScreen(manager));
          await tester.pumpAndSettle();
          await tester.enterText(draft(), '/wtf What failed?');
          await tester.pump();
          await tester.tap(findTooltip('Ask in side chat'));
          await tester.pump();
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pumpAndSettle();
          expect(
            find.textContaining(
              providerFailure
                  ? 'Check Model providers'
                  : 'Couldn’t finish this side chat',
            ),
            findsOneWidget,
          );
          await tester.tap(findTooltip('Close side chat'));
          await tester.pumpAndSettle();
          expect(
            tester.widget<TextField>(draft()).controller!.text,
            '/wtf What failed?',
          );
          expect(manager.sentPrompts, isEmpty);
          expect(manager.agent.methods, ['initialize']);
        },
      );
    }

    testWidgets('an upgrade never stops the parent or consumes the question', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
      await tester.pumpWidget(sideChatScreen(manager));
      await tester.pumpAndSettle();
      await tester.enterText(draft(), '/ask how long?');
      await tester.pump();
      await tester.tap(findTooltip('Ask in side chat'));
      await tester.pumpAndSettle();
      expect(find.text('Stop and continue free'), findsNothing);
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(manager.stopped, isEmpty);
      expect(manager.sentPrompts, isEmpty);
      expect(
        tester.widget<TextField>(draft()).controller!.text,
        '/ask how long?',
      );
    });

    testWidgets('aliases insert as leading commands and match whole tokens', (
      tester,
    ) async {
      final manager = _SideChatManager(fakeAcpSession());
      await tester.pumpWidget(sideChatScreen(manager));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<AcpComposer>(find.byType(AcpComposer))
          .controller;
      for (final alias in ['ask', 'wtf', 'btw', 'side']) {
        controller.setText('/$alias');
        controller.selectSlashCommand(controller.slashCommands.first);
        expect(controller.text, '/$alias ');
        expect(controller.isSideChat, isTrue);
        expect(controller.canSteerDraft, isFalse);
      }
      controller.setText('  /ASK\twhat happened?');
      expect(controller.isSideChat, isTrue);
      for (final text in ['/askmore', '/side/file', 'explain /wtf']) {
        controller.setText(text);
        expect(controller.isSideChat, isFalse);
      }
      expect(manager.agent.methods, isEmpty);
    });
  });

  group('resume in place', () {
    const stored = [
      AcpSessionInfo(
        sessionId: 'stored-1',
        cwd: '/home/dev/other',
        title: 'Fix the flaky parser test',
        updatedAt: '2026-11-20T10:00:00Z',
      ),
      AcpSessionInfo(
        sessionId: 'session-1',
        cwd: '/home/dev/project',
        title: 'The open conversation',
        updatedAt: '2026-11-21T10:00:00Z',
      ),
    ];
    const loadCapabilities = AcpAgentCapabilities(loadSession: true);

    Future<void> sendDraft(WidgetTester tester, String text) async {
      await tester.enterText(
        find.descendant(
          of: find.byType(AcpComposer),
          matching: find.byType(TextField),
        ),
        text,
      );
      await tester.pump();
      await tester.tap(findTooltip('Send'));
      await tester.pumpAndSettle();
    }

    Future<void> dismissNotice(WidgetTester tester) async {
      // The notice covers Send until it goes away.
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger).first)
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
    }

    testWidgets('/resume picks a stored session and loads it into this chat', (
      tester,
    ) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(key: key, capabilities: loadCapabilities)],
      )..storedSessions = stored;
      final changed = <AcpSessionKey>[];
      await tester.pumpWidget(
        _wrap(manager, embedded: true, onSessionChanged: changed.add),
      );
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume');

      // The command opens the picker instead of being sent as a prompt.
      expect(manager.storedSessionLists.single.cwd, '/home/dev/project');
      expect(find.text('Fix the flaky parser test'), findsOneWidget);

      manager.resumeInPlaceGate = Completer<void>();
      await tester.tap(find.text('Fix the flaky parser test'));
      // The loading spinner animates until the load finishes, so settle the
      // closing picker with fixed pumps.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      final request = manager.resumesInPlace.single;
      expect(request.key, key);
      expect(request.acpSessionId, 'stored-1');
      expect(request.cwd, '/home/dev/other');
      expect(request.title, 'Fix the flaky parser test');
      // Its own directories, not the open chat's: none here, passed as such.
      expect(request.additionalDirectories, isEmpty);
      // The current chat stays up, saying what is loading.
      expect(find.text('loading Fix the flaky parser test'), findsOneWidget);
      expect(changed, isEmpty);
      // Nothing can be sent to the session being replaced.
      await tester.enterText(
        find.descendant(
          of: find.byType(AcpComposer),
          matching: find.byType(TextField),
        ),
        'too early',
      );
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const ValueKey('acp-primary-button-visual')),
            )
            .onPressed,
        isNull,
      );

      manager.resumeInPlaceGate!.complete();
      await tester.pumpAndSettle();

      expect(find.textContaining('loading '), findsNothing);
      expect(changed.single.bridgeId, key.bridgeId);
      expect(changed.single.acpSessionId, 'stored-1');
    });

    for (final target in ['stored-1', 'fix the FLAKY parser test']) {
      testWidgets('/resume $target loads the matching session directly', (
        tester,
      ) async {
        final manager =
            FakeAcpSessionManager(
                sessions: [fakeAcpSession(capabilities: loadCapabilities)],
              )
              ..storedSessions = const [
                AcpSessionInfo(sessionId: 'other', cwd: '/', title: 'stored-1'),
                AcpSessionInfo(
                  sessionId: 'stored-1',
                  cwd: '/repo',
                  title: 'Fix the flaky parser test',
                  additionalDirectories: ['/shared'],
                ),
              ];
        final changed = <AcpSessionKey>[];
        await tester.pumpWidget(
          _wrap(manager, embedded: true, onSessionChanged: changed.add),
        );
        await tester.pumpAndSettle();

        await sendDraft(tester, '  /resume\t $target  ');

        expect(manager.sentPrompts, isEmpty);
        expect(changed.single.acpSessionId, 'stored-1');
        final request = manager.resumesInPlace.single;
        expect(request.cwd, '/repo');
        expect(request.additionalDirectories, ['/shared']);
        expect(request.title, 'Fix the flaky parser test');
        expect(find.text('Fix the flaky parser test'), findsNothing);
      });
    }

    testWidgets('/resume accepts an ID when the agent cannot list sessions', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(capabilities: loadCapabilities)],
      );
      await tester.pumpWidget(_wrap(manager, embedded: true));
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume opaque-123');

      expect(manager.resumesInPlace.single.acpSessionId, 'opaque-123');
      expect(manager.resumesInPlace.single.additionalDirectories, isEmpty);
      expect(manager.sentPrompts, isEmpty);
    });

    testWidgets('/resume can still load IDs when file discovery fails', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(capabilities: loadCapabilities)],
      );
      final discovery = MockAgentSessionDiscoveryService();
      registerFallbackValue(MockSshSession());
      when(
        () => discovery.discoverSessionsStream(
          any(),
          workingDirectory: any(named: 'workingDirectory'),
          maxPerTool: any(named: 'maxPerTool'),
          toolName: any(named: 'toolName'),
        ),
      ).thenAnswer(
        (_) => Stream.value(
          DiscoveredSessionsResult(
            sessions: const [],
            failedTools: const ['Copilot CLI'],
          ),
        ),
      );
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          hasActiveSshSession: true,
          overrides: [
            agentSessionDiscoveryServiceProvider.overrideWithValue(discovery),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await sendDraft(tester, '/resume Some name');
      expect(find.textContaining('Couldn’t load sessions'), findsOneWidget);
      expect(manager.resumesInPlace, isEmpty);
      await dismissNotice(tester);

      await sendDraft(tester, '/resume opaque-123');
      expect(manager.storedSessionLists, hasLength(2));
      expect(manager.resumesInPlace.single.acpSessionId, 'opaque-123');
      expect(manager.sentPrompts, isEmpty);
    });

    testWidgets('/resume asks which of two sessions with the same name', (
      tester,
    ) async {
      final manager =
          FakeAcpSessionManager(
              sessions: [fakeAcpSession(capabilities: loadCapabilities)],
            )
            ..storedSessions = const [
              AcpSessionInfo(sessionId: 'a', cwd: '/one', title: 'Review'),
              AcpSessionInfo(sessionId: 'b', cwd: '/two', title: 'Review'),
              AcpSessionInfo(sessionId: 'c', cwd: '/three', title: 'Other'),
            ];
      await tester.pumpWidget(_wrap(manager, embedded: true));
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume review');

      expect(manager.resumesInPlace, isEmpty);
      expect(find.text('Review'), findsNWidgets(2));
      expect(find.text('Other'), findsNothing);
      await tester.tap(find.text('Review').last);
      await tester.pumpAndSettle();
      expect(manager.resumesInPlace.single.acpSessionId, 'b');
    });

    testWidgets('/resume stays in this chat for a missing or current name', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(capabilities: loadCapabilities)],
      )..storedSessions = stored;
      await tester.pumpWidget(_wrap(manager, embedded: true));
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume no such session');
      expect(find.textContaining('No matching session'), findsOneWidget);
      await dismissNotice(tester);
      await sendDraft(tester, '/resume The open conversation');

      expect(find.text('This session is already open.'), findsOneWidget);
      expect(manager.sentPrompts, isEmpty);
      expect(manager.resumesInPlace, isEmpty);
      expect(find.text('Fix the flaky parser test'), findsNothing);
    });

    testWidgets('the open session cannot be picked again', (tester) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(key: key, capabilities: loadCapabilities)],
      )..storedSessions = stored;
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Resume another session'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('The open conversation'));
      await tester.pumpAndSettle();

      expect(manager.resumesInPlace, isEmpty);
      expect(find.text('Fix the flaky parser test'), findsOneWidget);
    });

    testWidgets('a failed load keeps the chat and says why', (tester) async {
      final key = fakeAcpKey();
      final manager =
          FakeAcpSessionManager(
              sessions: [
                fakeAcpSession(key: key, capabilities: loadCapabilities),
              ],
            )
            ..storedSessions = stored
            ..resumeInPlaceResult = const AcpSessionLaunchFailed(
              null,
              AcpSessionError(
                kind: AcpSessionErrorKind.unknown,
                message:
                    'Stop the current turn before resuming another '
                    'session.',
              ),
            );
      final changed = <AcpSessionKey>[];
      await tester.pumpWidget(
        _wrap(manager, embedded: true, onSessionChanged: changed.add),
      );
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume');
      await tester.tap(find.text('Fix the flaky parser test'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Stop the current turn'), findsOneWidget);
      expect(changed, isEmpty);
      expect(find.byType(AcpComposer), findsOneWidget);
    });

    testWidgets('an agent that cannot load sessions gets no /resume', (
      tester,
    ) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(key: key)],
      )..storedSessions = stored;
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      await sendDraft(tester, '/resume');

      // Left to the agent as an ordinary prompt: no picker opens.
      expect(manager.storedSessionLists, isEmpty);
      expect(find.text('Fix the flaky parser test'), findsNothing);
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text('Resume another session'), findsNothing);
    });
  });

  testWidgets('a failed fork surfaces a safe error snackbar', (tester) async {
    final manager =
        FakeAcpSessionManager(
            sessions: [fakeAcpSession(capabilities: fakeAcpForkCapabilities())],
          )
          ..forkResults.add(
            const AcpSessionLaunchFailed(
              null,
              AcpSessionError(
                kind: AcpSessionErrorKind.unknown,
                message: 'Fork could not start.',
              ),
            ),
          );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fork session'));
    await tester.pumpAndSettle();

    expect(manager.forkCount, 1);
    expect(find.text('Fork could not start.'), findsOneWidget);
  });

  testWidgets('a blocked fork stops the blocking session and retries after '
      'stop-and-continue', (tester) async {
    final currentKey = fakeAcpKey();
    final blockingKey = fakeAcpKey(acpSessionId: 'blocking');
    final manager =
        FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: currentKey,
                capabilities: fakeAcpForkCapabilities(),
              ),
              fakeAcpSession(key: blockingKey, title: 'Busy session'),
            ],
          )
          ..forkResults.addAll([
            AcpSessionLaunchBlocked(
              AcpConcurrencyRequiresChoice(
                blockingSessionKeys: [blockingKey.value],
              ),
            ),
            const AcpSessionLaunchFailed(
              null,
              AcpSessionError(
                kind: AcpSessionErrorKind.unknown,
                message: 'Retry failed.',
              ),
            ),
          ]);
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fork session'));
    await tester.pumpAndSettle();

    // The shared concurrency choice is presented.
    expect(find.text('Stop and continue free'), findsOneWidget);
    await tester.tap(find.text('Stop and continue free'));
    await tester.pumpAndSettle();

    // The blocking session was stopped and the fork was retried.
    expect(manager.stopped, contains(blockingKey.value));
    expect(manager.forkCount, 2);
    expect(find.text('Retry failed.'), findsOneWidget);
  });

  testWidgets('a free fork never offers to stop its own parent session', (
    tester,
  ) async {
    final currentKey = fakeAcpKey();
    final manager =
        FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: currentKey,
                capabilities: fakeAcpForkCapabilities(),
              ),
            ],
          )
          ..forkResults.add(
            AcpSessionLaunchBlocked(
              AcpConcurrencyRequiresChoice(
                blockingSessionKeys: [currentKey.value],
              ),
            ),
          );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fork session'));
    await tester.pumpAndSettle();

    expect(find.text('Stop and continue free'), findsNothing);
    expect(find.text('Unlock parallel native chats'), findsOneWidget);
    expect(find.textContaining('keeps the parent connected'), findsOneWidget);
    expect(manager.stopped, isEmpty);
  });

  testWidgets(
    'embedded native chat keeps prose proportional and machine text configured',
    (tester) async {
      final session = fakeAcpSession(
        timeline: fakeAcpTimeline('Scaled native response'),
      );
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(const Size(1100, 800));
      await tester.pumpWidget(
        _wrap(
          FakeAcpSessionManager(sessions: [session]),
          size: const Size(1100, 800),
          embedded: true,
          preferredFontSize: 20,
          preferredFontFamily: 'Roboto Mono',
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(AgentChatScreen)).width, 1100);
      expect(tester.takeException(), isNull);

      expect(find.text('sessions'), findsNothing);
      expect(find.byType(AppBar), findsNothing);
      expect(findTooltip('MonkeyMux windows'), findsNothing);
      final threadContext = tester.element(find.byType(AcpMessageThread));
      expect(
        MediaQuery.of(threadContext).textScaler.scale(14),
        closeTo(20, 0.01),
      );
      expect(
        AcpChatTypography.monoStyleOf(threadContext).fontFamily,
        contains('RobotoMono'),
      );
      expect(
        Theme.of(threadContext).textTheme.bodyMedium?.fontFamily,
        isNot(contains('RobotoMono')),
        reason: 'terminal font settings must not replace proportional prose',
      );
    },
  );

  testWidgets('pinch zoom resizes native chat and commits the font size', (
    tester,
  ) async {
    final committed = <double>[];
    final session = fakeAcpSession(
      timeline: fakeAcpTimeline('Pinch-resizable response'),
    );
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [session]),
        embedded: true,
        preferredFontSize: 14,
        onFontSizeCommitted: committed.add,
      ),
    );
    await tester.pumpAndSettle();

    final target = find.byType(TerminalPinchZoomGestureHandler);
    final center = tester.getCenter(target);
    final first = await tester.createGesture(pointer: 21);
    final second = await tester.createGesture(pointer: 22);
    await first.down(center - const Offset(30, 0));
    await second.down(center + const Offset(30, 0));
    await tester.pump();
    await second.moveTo(center + const Offset(60, 0));
    await tester.pump();

    expect(find.text('21 pt'), findsOneWidget);
    final threadContext = tester.element(find.byType(AcpMessageThread));
    expect(MediaQuery.of(threadContext).textScaler.scale(14), closeTo(21, 0.1));

    await first.up();
    await second.up();
    await tester.pump();
    expect(committed.single, closeTo(21, 0.1));
  });

  testWidgets('native chat shows working state and determinate plan progress', (
    tester,
  ) async {
    final session = fakeAcpSession(
      promptStatus: AcpPromptStatus.streaming,
      plan: const [
        AcpPlanEntry(
          content: 'done',
          priority: AcpPlanPriority.high,
          status: AcpPlanStatus.completed,
        ),
        AcpPlanEntry(
          content: 'next',
          priority: AcpPlanPriority.medium,
          status: AcpPlanStatus.inProgress,
        ),
      ],
      timeline: fakeAcpTimeline('Working response'),
    );
    await tester.pumpWidget(
      _wrap(FakeAcpSessionManager(sessions: [session]), embedded: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('agent is working'), findsNothing);
    final cursor = find.byKey(const ValueKey('acp-running-cursor'));
    expect(cursor, findsOneWidget);
    expect(find.byType(CursorBlock), findsOneWidget);
    expect(
      tester.getTopLeft(cursor).dy,
      greaterThan(tester.getBottomLeft(find.text('Working response')).dy),
      reason: 'the running cursor belongs below transcript content',
    );
    final statusStripProgress = tester
        .widgetList<LinearProgressIndicator>(
          find.byType(LinearProgressIndicator),
        )
        .where((indicator) => indicator.minHeight == 2);
    expect(
      statusStripProgress,
      isEmpty,
      reason: 'embedded status progress belongs to terminal chrome only',
    );
  });

  testWidgets('a turn the agent starts on its own shows the running cursor', (
    tester,
  ) async {
    final idle = fakeAcpSession(timeline: fakeAcpTimeline('Monitor event'));
    final manager = FakeAcpSessionManager(sessions: [idle]);
    await tester.pumpWidget(_wrap(manager, embedded: true));
    await tester.pump();
    final cursor = find.byKey(const ValueKey('acp-running-cursor'));
    expect(cursor, findsNothing);

    manager.emit(
      AcpSessionManagerState(
        sessions: [
          idle.copyWith(backgroundWork: AcpBackgroundWork(agentTurn: true)),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(cursor, findsOneWidget);
    expect(find.byType(AcpComposer), findsOneWidget);
  });

  testWidgets('running cursor stays beside the final usage detail', (
    tester,
  ) async {
    const size = Size(320, 640);
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final session = fakeAcpSession(
      promptStatus: AcpPromptStatus.streaming,
      timeline: fakeAcpTimeline('Working response'),
    );
    final manager = FakeAcpSessionManager(sessions: [session]);
    await tester.pumpWidget(_wrap(manager, embedded: true, size: size));
    await tester.pump();

    final cursor = find.byKey(const ValueKey('acp-running-cursor'));
    final footer = find.byKey(const ValueKey('acp-message-thread-footer'));
    expect(footer, findsOneWidget);

    for (final (usage, lastDetail) in [
      (const AcpUsageUpdate(used: 400, size: 1000), '40%'),
      (
        const AcpUsageUpdate(
          used: 400,
          size: 1000,
          extensions: {
            'cost': {'amount': 10, 'currency': 'session credits'},
          },
        ),
        '10 session credits',
      ),
    ]) {
      manager.emit(
        AcpSessionManagerState(sessions: [session.copyWith(usage: usage)]),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final label = find.descendant(
        of: find.byType(AcpUsageView),
        matching: find.text(lastDetail),
      );
      expect(footer, findsNothing);
      expect(cursor, findsOneWidget);
      expect(
        tester.getCenter(cursor).dy,
        closeTo(tester.getCenter(label).dy, 1),
      );
      expect(
        tester.getTopLeft(cursor).dx,
        greaterThan(tester.getTopRight(label).dx),
      );
    }

    manager.emit(
      AcpSessionManagerState(
        sessions: [
          session.copyWith(
            promptStatus: AcpPromptStatus.idle,
            usage: const AcpUsageUpdate(used: 400, size: 1000),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AcpUsageView), findsOneWidget);
    expect(cursor, findsNothing);
  });

  testWidgets(
    'usage indicator shows active model and updates on model change',
    (tester) async {
      final session = fakeAcpSession(
        configOptions: const [
          AcpSelectConfigOption(
            id: 'model',
            name: 'Model',
            category: 'model',
            currentValue: 'claude-opus-4-6',
            options: [
              AcpConfigValue(value: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
              AcpConfigValue(
                value: 'claude-sonnet-4-6',
                name: 'Claude Sonnet 4.6',
              ),
            ],
          ),
        ],
        timeline: AcpTimeline(
          entries: [
            AcpMessageEntry(
              order: 0,
              role: AcpMessageRole.user,
              content: const [AcpTextContent('Check status')],
            ),
            AcpMessageEntry(
              order: 1,
              role: AcpMessageRole.agent,
              content: const [AcpTextContent('All green.')],
            ),
          ],
        ),
      ).copyWith(usage: const AcpUsageUpdate(used: 667000, size: 872000));
      final manager = FakeAcpSessionManager(sessions: [session]);
      await tester.pumpWidget(_wrap(manager, embedded: true));
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('667k / 872k context'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Opus 4.6'),
        ),
        findsOneWidget,
      );

      manager.emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(
              configOptions: const [
                AcpSelectConfigOption(
                  id: 'model',
                  name: 'Model',
                  category: 'model',
                  currentValue: 'claude-sonnet-4-6',
                  options: [
                    AcpConfigValue(
                      value: 'claude-opus-4-6',
                      name: 'Claude Opus 4.6',
                    ),
                    AcpConfigValue(
                      value: 'claude-sonnet-4-6',
                      name: 'Claude Sonnet 4.6',
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Sonnet 4.6'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Opus 4.6'),
        ),
        findsNothing,
      );
    },
  );

  testWidgets(
    'usage indicator reflects in-use model during active turn and chat log shows model change line',
    (tester) async {
      const modelOptionsSonnet = [
        AcpSelectConfigOption(
          id: 'model',
          name: 'Model',
          category: 'model',
          currentValue: 'claude-sonnet-4-6',
          options: [
            AcpConfigValue(value: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
            AcpConfigValue(
              value: 'claude-sonnet-4-6',
              name: 'Claude Sonnet 4.6',
            ),
          ],
        ),
      ];
      final turn1 =
          fakeAcpSession(
            configOptions: modelOptionsSonnet,
            promptStatus: AcpPromptStatus.streaming,
            timeline: AcpTimeline(
              entries: [
                AcpMessageEntry(
                  order: 0,
                  role: AcpMessageRole.user,
                  content: const [AcpTextContent('Audit the auth flow')],
                ),
                AcpMessageEntry(
                  order: 1,
                  role: AcpMessageRole.agent,
                  content: const [
                    AcpTextContent('Inspecting auth handlers...'),
                  ],
                ),
              ],
            ),
          ).copyWith(
            activeModel: const AcpActiveModel(
              id: 'claude-opus-4-6',
              label: 'Claude Opus 4.6',
            ),
            deferredConfigOptionIds: const {'model'},
            usage: const AcpUsageUpdate(used: 120000, size: 1000000),
          );
      final manager = FakeAcpSessionManager(sessions: [turn1]);
      await tester.pumpWidget(_wrap(manager, embedded: true));
      await tester.pump();

      // Bottom usage indicator shows the in-progress turn's model (Opus),
      // while the quick selector shows what the user selected next (Sonnet).
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Opus 4.6'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Sonnet 4.6'),
        ),
        findsNothing,
      );
      expect(find.text('Claude Sonnet 4.6'), findsOneWidget);

      // Once Turn 2 runs on Sonnet, the chat log renders the subtle italic
      // transition line and the bottom usage badge switches to Sonnet.
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            turn1.copyWith(
              promptStatus: AcpPromptStatus.idle,
              deferredConfigOptionIds: const {},
              configOptions: modelOptionsSonnet,
              activeModel: const AcpActiveModel(
                id: 'claude-sonnet-4-6',
                label: 'Claude Sonnet 4.6',
              ),
              usage: const AcpUsageUpdate(used: 145000, size: 200000),
              timeline: AcpTimeline(
                entries: [
                  AcpMessageEntry(
                    order: 0,
                    role: AcpMessageRole.user,
                    content: const [AcpTextContent('Audit the auth flow')],
                  ),
                  AcpMessageEntry(
                    order: 1,
                    role: AcpMessageRole.agent,
                    content: const [AcpTextContent('Auth flow looks solid.')],
                  ),
                  const AcpModelChangeEntry(
                    order: 2,
                    previousModelLabel: 'Claude Opus 4.6',
                    modelLabel: 'Claude Sonnet 4.6',
                    previousModelId: 'claude-opus-4-6',
                    modelId: 'claude-sonnet-4-6',
                  ),
                  AcpMessageEntry(
                    order: 3,
                    role: AcpMessageRole.user,
                    content: const [AcpTextContent('Add regression tests')],
                  ),
                  AcpMessageEntry(
                    order: 4,
                    role: AcpMessageRole.agent,
                    content: const [AcpTextContent('Added unit tests.')],
                  ),
                ],
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      final changeFinder = find.text('Claude Opus 4.6 → Claude Sonnet 4.6');
      expect(changeFinder, findsOneWidget);
      expect(
        tester.widget<Text>(changeFinder).style?.fontStyle,
        FontStyle.italic,
      );
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Sonnet 4.6'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AcpUsageView),
          matching: find.text('Claude Opus 4.6'),
        ),
        findsNothing,
      );
    },
  );

  testWidgets('sticky prompt tap escapes live auto-scroll', (tester) async {
    final entries = <AcpTimelineEntry>[
      AcpMessageEntry(
        order: 0,
        role: AcpMessageRole.user,
        messageId: 'sticky-user',
        content: const [AcpTextContent('take me back to this prompt')],
      ),
      AcpMessageEntry(
        order: 1,
        role: AcpMessageRole.agent,
        messageId: 'long-response',
        content: [
          AcpTextContent(
            List.generate(
              24,
              (index) => 'Response paragraph $index with enough words to wrap.',
            ).join('\n\n'),
          ),
        ],
      ),
    ];
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(timeline: AcpTimeline(entries: entries))],
    );
    await tester.pumpWidget(_wrap(manager, embedded: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    final scrollable = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    expect(position.pixels, closeTo(position.maxScrollExtent, 1));
    position.jumpTo(100);
    await tester.pump();
    await tester.pump();
    expect(
      find.byKey(const ValueKey('acp-sticky-user-prompt')),
      findsOneWidget,
    );
    expect(
      find.text('take me back to this prompt', skipOffstage: false),
      findsOneWidget,
    );

    final threadContext = tester.element(find.byType(AcpMessageThread));
    ScrollStartNotification(
      metrics: position,
      context: threadContext,
      dragDetails: DragStartDetails(),
    ).dispatch(threadContext);
    ScrollEndNotification(
      metrics: FixedScrollMetrics(
        minScrollExtent: position.minScrollExtent,
        maxScrollExtent: position.maxScrollExtent,
        pixels: position.maxScrollExtent,
        viewportDimension: position.viewportDimension,
        axisDirection: AxisDirection.down,
        devicePixelRatio: 1,
      ),
      context: threadContext,
    ).dispatch(threadContext);
    ScrollMetricsNotification(
      metrics: position,
      context: threadContext,
    ).dispatch(threadContext);
    await tester.tap(find.byKey(const ValueKey('acp-sticky-user-prompt')));
    await tester.pumpAndSettle();

    expect(position.pixels, lessThan(40));
    expect(find.text('take me back to this prompt'), findsOneWidget);
    expect(chatOffersLatest(tester), isTrue);
  });

  testWidgets('user scrolling up is not overridden by streaming updates', (
    tester,
  ) async {
    final key = fakeAcpKey();
    final entries = <AcpTimelineEntry>[
      for (var index = 0; index < 30; index++)
        AcpMessageEntry(
          order: index,
          role: AcpMessageRole.agent,
          messageId: 'message-$index',
          content: [AcpTextContent('Response line $index ' * 4)],
        ),
    ];
    final session = fakeAcpSession(
      key: key,
      promptStatus: AcpPromptStatus.streaming,
      timeline: AcpTimeline(entries: entries),
    );
    final manager = FakeAcpSessionManager(sessions: [session]);
    await tester.pumpWidget(_wrap(manager, embedded: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final scrollable = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(scrollable.first).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    await tester.drag(find.byType(AcpMessageThread), const Offset(0, 40));
    await tester.pump();
    final userPosition = position.pixels;
    expect(userPosition, lessThan(position.maxScrollExtent));

    final threadContext = tester.element(find.byType(AcpMessageThread));
    final horizontalMetrics = FixedScrollMetrics(
      minScrollExtent: 0,
      maxScrollExtent: 100,
      pixels: 100,
      viewportDimension: 100,
      axisDirection: AxisDirection.right,
      devicePixelRatio: 1,
    );
    ScrollStartNotification(
      metrics: horizontalMetrics,
      context: threadContext,
      dragDetails: DragStartDetails(),
    ).dispatch(threadContext);
    ScrollEndNotification(
      metrics: horizontalMetrics,
      context: threadContext,
    ).dispatch(threadContext);
    await tester.pump();

    final updated = session.copyWith(
      timeline: AcpTimeline(
        entries: [
          ...entries,
          AcpMessageEntry(
            order: 31,
            role: AcpMessageRole.agent,
            messageId: 'new-message',
            content: const [AcpTextContent('New streaming output')],
          ),
        ],
      ),
      lastActivityAt: DateTime(2026, 1, 2),
    );
    manager.emit(AcpSessionManagerState(sessions: [updated]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(position.pixels, closeTo(userPosition, 1));
    expect(chatOffersLatest(tester), isTrue);
  });

  for (final (what, loaded, from, until) in [
    ('the rest came', AcpEarlierMessages.none, 0, 60),
    // The end of it is missing too.
    ('a part came', AcpEarlierMessages.onHost, 5, 55),
    ('nothing came', AcpEarlierMessages.onHost, 30, 60),
  ]) {
    testWidgets('loads earlier messages from the top and keeps the place when '
        '$what', (tester) async {
      // The conversation has 60 messages. The chat opens with the last 30, and
      // numbers what it has from the first one.
      AcpSessionState chat(
        AcpEarlierMessages earlier, {
        int from = 30,
        int until = 60,
      }) =>
          fakeAcpSession(
            timeline: AcpTimeline(
              entries: [
                for (var index = from; index < until; index++)
                  AcpMessageEntry(
                    order: index - from,
                    role: AcpMessageRole.agent,
                    content: [AcpTextContent('Response $index. ' * 12)],
                  ),
              ],
            ),
          ).copyWith(
            earlierMessages: earlier,
            // Says that messages are missing, below the last one.
            warning: earlier == AcpEarlierMessages.none
                ? null
                : const AcpSessionError(
                    kind: AcpSessionErrorKind.replayOverflow,
                    message: 'Some messages are missing here.',
                  ),
          );
      final manager = FakeAcpSessionManager(
        sessions: [chat(AcpEarlierMessages.onHost)],
      );
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();
      final button = find.text('Load earlier messages');
      final scrollable = find.descendant(
        of: find.byType(AcpMessageThread),
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scrollable.first).position;
      for (var i = 0; i < 40 && button.hitTestable().evaluate().isEmpty; i++) {
        await tester.drag(find.byType(AcpMessageThread), const Offset(0, 400));
        await tester.pumpAndSettle();
      }
      final first = find.textContaining('Response 30.', findRichText: true);
      expect(
        tester.getRect(button).bottom,
        lessThan(tester.getRect(first.first).top),
      );
      await tester.tap(button);
      expect(manager.earlierMessageLoads, [
        manager.state.sessions.single.key.value,
      ]);

      manager.emit(
        AcpSessionManagerState(sessions: [chat(AcpEarlierMessages.loading)]),
      );
      await tester.pumpAndSettle();
      expect(button, findsNothing);
      expect(find.textContaining('Loading earlier messages'), findsOneWidget);
      final top = tester.getRect(first.first).top;

      manager.emit(
        AcpSessionManagerState(
          sessions: [chat(loaded, from: from, until: until)],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Loading earlier messages'), findsNothing);
      expect(tester.getRect(first.first).top, closeTo(top, 1));
      if (from < 30) expect(position.extentBefore, greaterThan(400));
    });
  }

  group('a conversation that the host sends in parts', () {
    late FakeHistoryHost host;
    late AcpTimelineBuilder live;
    late _PagingAcpSessionManager manager;

    AcpSessionManagerState state() => AcpSessionManagerState(
      sessions: [
        FakeHistoryHost.session(
          live.snapshot(),
          initialization: AcpInitializeResult(
            protocolVersion: 1,
            agentCapabilities: fakeAcpForkCapabilities(),
          ),
        ),
      ],
    );

    void start({
      void Function(FakeHistoryHost host)? earlier,
      bool hasCursors = false,
    }) {
      host = FakeHistoryHost(turns: 12, hasCursors: hasCursors);
      earlier?.call(host);
      for (var turn = 12; turn < 90; turn++) {
        host.addTurn();
      }
      live = host.live(turns: 6);
      manager = _PagingAcpSessionManager(host, state().sessions);
      addTearDown(manager.dispose);
    }

    Finder row(String text) => find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.text(text, findRichText: true),
    );

    void selectStop(WidgetTester tester, int stop) => tester
        .widget<AcpPromptRail>(find.byType(AcpPromptRail))
        .onSelected(stop);

    testWidgets('has all its prompts on the rail', (tester) async {
      start();
      await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
      await tester.pumpAndSettle();
      expect(row('Answer 89').hitTestable(), findsOneWidget);
      expect(promptRailStops(tester), (count: 90, current: 90));
      expect(find.text('Load earlier messages'), findsNothing);

      selectStop(tester, 20);
      await tester.pumpAndSettle();
      expect(row('Prompt 20').hitTestable(), findsOneWidget);
      expect(row('Answer 89'), findsNothing);
      expect(promptRailStops(tester), (count: 90, current: 20));
      expect(chatOffersLatest(tester), isTrue);

      // The agent goes on meanwhile, and the reader stays.
      final top = tester.getTopLeft(row('Prompt 20')).dy;
      FakeHistoryHost.apply(live, host.addTurn());
      manager.emit(state());
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(row('Prompt 20')).dy, top);
      expect(promptRailStops(tester), (count: 91, current: 20));

      await tester.tapAt(latestLine(tester));
      await tester.pumpAndSettle();
      expect(row('Answer 90').hitTestable(), findsOneWidget);
      expect(chatOffersLatest(tester), isFalse);
      expect(promptRailStops(tester), (count: 91, current: 91));
    });

    testWidgets('exports the part that is shown', (tester) async {
      start();
      final actions = AcpChatActionsController();
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: FakeHistoryHost.key,
          embedded: true,
          chatActions: actions,
        ),
      );
      await tester.pumpAndSettle();
      selectStop(tester, 40);
      await tester.pumpAndSettle();
      actions.exportTranscript();
      await tester.pumpAndSettle();
      final source = tester
          .widget<AcpTranscriptExportSheet>(
            find.byType(AcpTranscriptExportSheet),
          )
          .source;
      final markdown = buildAcpTranscriptMarkdown(source).markdown;
      expect(markdown, contains('Prompt 40'));
      expect(markdown, isNot(contains('Prompt 89')));
      expect(source.historyGaps, {
        AcpTranscriptHistoryGap.notLoaded,
        AcpTranscriptHistoryGap.laterNotLoaded,
      });
      expect(
        find.byKey(const ValueKey('acp-export-later-notice')),
        findsOneWidget,
      );
    });

    testWidgets('opens again where it was left', (tester) async {
      start();
      final histories = AcpChatHistories(manager);
      addTearDown(histories.dispose);
      AcpChatScrollState? left;
      Future<void> show(AcpChatHistories histories) async {
        await tester.pumpWidget(
          _wrap(
            manager,
            routeKey: FakeHistoryHost.key,
            embedded: true,
            initialScrollState: left,
            onScrollChanged: (_, state) => left = state,
            overrides: [acpChatHistoriesProvider.overrideWithValue(histories)],
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(histories);
      selectStop(tester, 20);
      await tester.pumpAndSettle();
      final top = tester.getTopLeft(row('Prompt 20')).dy;
      await tester.pumpWidget(const SizedBox.shrink());
      await show(histories);
      expect(tester.getTopLeft(row('Prompt 20')).dy, closeTo(top, 1));

      // A place no longer remembered gives way to the newest messages.
      await tester.pumpWidget(const SizedBox.shrink());
      final others = AcpChatHistories(manager);
      addTearDown(others.dispose);
      await show(others);
      expect(row('Answer 89').hitTestable(), findsOneWidget);
      expect(chatOffersLatest(tester), isFalse);
    });

    testWidgets('keeps the place of every chat', (tester) async {
      start();
      final session = manager.state.sessions.single;
      final keys = [
        for (var chat = 0; chat < 6; chat++)
          AcpSessionKey.of(
            hostId: 1,
            providerId: 'claude',
            bridgeId: 'bridge-$chat',
            acpSessionId: FakeHistoryHost.sessionId,
          ),
      ];
      manager.emit(
        AcpSessionManagerState(
          sessions: [for (final key in keys) session.copyWith(key: key)],
        ),
      );
      final histories = AcpChatHistories(manager);
      addTearDown(histories.dispose);
      final left = <AcpSessionKey, AcpChatScrollState>{};
      Future<void> show(AcpSessionKey key) async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          _wrap(
            manager,
            routeKey: key,
            embedded: true,
            initialScrollState: left[key],
            onScrollChanged: (key, state) => left[key] = state,
            overrides: [acpChatHistoriesProvider.overrideWithValue(histories)],
          ),
        );
        await tester.pumpAndSettle();
      }

      final tops = <double>[];
      for (final (chat, key) in keys.indexed) {
        await show(key);
        selectStop(tester, 20 + chat * 5);
        await tester.pumpAndSettle();
        // Not at the start of a page, nor of a row.
        await tester.drag(find.byType(AcpMessageThread), const Offset(0, -90));
        await tester.pumpAndSettle();
        tops.add(tester.getTopLeft(row('Answer ${21 + chat * 5}')).dy);
      }
      for (final (chat, key) in keys.indexed) {
        await show(key);
        expect(
          tester.getTopLeft(row('Answer ${21 + chat * 5}')).dy,
          closeTo(tops[chat], 1),
        );
        expect(promptRailStops(tester).count, 90);
      }
    });

    testWidgets('stays in place when another device goes back', (tester) async {
      start();
      await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
      await tester.pumpAndSettle();
      selectStop(tester, 20);
      await tester.pumpAndSettle();
      final top = tester.getTopLeft(row('Prompt 20')).dy;
      await tester.runAsync(() => host.rewindLive(live, turns: 60));
      manager.emit(state());
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(row('Prompt 20')).dy, top);
      expect(promptRailStops(tester), (count: 60, current: 20));

      // What it reads is gone after this one, and the end is there instead.
      await tester.runAsync(() => host.rewindLive(live, turns: 12));
      manager.emit(state());
      await tester.pumpAndSettle();
      expect(row('Answer 11').hitTestable(), findsOneWidget);
      expect(row('Prompt 20'), findsNothing);
      expect(promptRailStops(tester).count, 12);
    });

    testWidgets('a rewind on another device leaves a jump its prompt', (
      tester,
    ) async {
      for (final wait in [0, 20, 90]) {
        start();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
        await tester.pumpAndSettle();
        // One that has to be loaded, and back from there.
        for (final (stop, left) in [(20, 80), (70, 75), (30, 60)]) {
          selectStop(tester, stop);
          await tester.pump(Duration(milliseconds: wait));
          await tester.runAsync(() => host.rewindLive(live, turns: left));
          manager.emit(state());
          await tester.pumpAndSettle();
          expect(chatRowsOnScreen(tester).values.first, closeTo(0, 0.5));
          expect(
            tester.getTopLeft(row('Prompt $stop')).dy -
                tester.getTopLeft(find.byType(AcpMessageThread)).dy,
            inInclusiveRange(0, 30),
          );
          expect(promptRailStops(tester), (count: left, current: stop));
        }
        // It takes the prompt itself, and the chat goes to its end.
        selectStop(tester, 55);
        await tester.pump(Duration(milliseconds: wait));
        await tester.runAsync(() => host.rewindLive(live, turns: 40));
        manager.emit(state());
        await tester.pumpAndSettle();
        expect(row('Prompt 55'), findsNothing);
        expect(row('Answer 39').hitTestable(), findsOneWidget);
        expect(promptRailStops(tester).count, 40);
      }
    });

    testWidgets('edits and forks from an old message', (tester) async {
      start(hasCursors: true);
      await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
      await tester.pumpAndSettle();
      selectStop(tester, 20);
      await tester.pumpAndSettle();
      Future<void> openActions(String text) async {
        final shown = tester.getRect(row(text));
        double distance(Rect corner) =>
            (corner.center.dy - shown.center.dy).abs();
        final corner = find
            .byKey(const ValueKey('acp-entry-corner'))
            .evaluate()
            .map((element) => tester.getRect(find.byWidget(element.widget)))
            .reduce((a, b) => distance(a) < distance(b) ? a : b);
        await tester.tapAt(corner.center);
        await tester.pumpAndSettle();
      }

      await openActions('Answer 21');
      await tester.tap(findTooltip('Fork after this message'));
      await tester.pumpAndSettle();
      expect(manager.forkCursorIds, [FakeHistoryHost.cursorOf(22)]);
      expect(manager.pagedCursors.single?.canFork, isTrue);

      await openActions('Prompt 21');
      manager.onRewind = () async {
        await host.rewindLive(live, turns: 21);
        manager.emit(state());
        return (error: null, mayHaveRemoved: true);
      };
      await tester.tap(findTooltip('Edit message'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Edit message'));
      await tester.pumpAndSettle();
      expect(manager.rewindCursorIds, [FakeHistoryHost.cursorOf(21)]);
      expect(manager.pagedCursors.last?.canRewind, isTrue);
      // The conversation ends before the message, which can be sent again.
      expect(row('Answer 20').hitTestable(), findsOneWidget);
      expect(row('Prompt 21'), findsNothing);
      expect(chatOffersLatest(tester), isFalse);
      expect(promptRailStops(tester).count, 21);
      expect(
        tester
            .widget<TextField>(
              find.descendant(
                of: find.byType(AcpComposer),
                matching: find.byType(TextField),
              ),
            )
            .controller!
            .text,
        'Prompt 21',
      );
    });

    testWidgets('opens a subagent with its earlier part and what it does now', (
      tester,
    ) async {
      start(
        earlier: (host) =>
            host.addSubagent(title: 'Scout', answer: 'Found it long ago'),
      );
      await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
      await tester.pumpAndSettle();
      selectStop(tester, 11);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Scout').first);
      await tester.pumpAndSettle();
      expect(find.byType(AcpSubagentWindow), findsOneWidget);
      Finder said(String text) => find.descendant(
        of: find.byType(AcpSubagentWindow),
        matching: find.textContaining(text, findRichText: true),
      );
      expect(said('Found it long ago'), findsWidgets);

      // The newest messages, which the chat does not show now, get the rest.
      FakeHistoryHost.apply(
        live,
        host.addSubagentAnswer(title: 'Scout', answer: 'Found another'),
      );
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            FakeHistoryHost.session(live.snapshot()).copyWith(
              childStates: {
                'Scout': (
                  title: 'Scout',
                  description: null,
                  status: 'running',
                  canCancel: false,
                  stopping: false,
                ),
              },
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(said('Found it long ago'), findsWidgets);
      expect(said('Found another'), findsWidgets);
    });

    testWidgets('waits for its connection', (tester) async {
      start();
      manager
        ..connected = false
        ..emit(
          AcpSessionManagerState(
            sessions: [
              FakeHistoryHost.session(
                live.snapshot(),
                status: AcpConnectionStatus.connecting,
              ),
            ],
          ),
        );
      await tester.pumpWidget(_wrap(manager, routeKey: FakeHistoryHost.key));
      await tester.pumpAndSettle();
      expect(promptRailStops(tester).count, 6);
      expect(host.requests, isEmpty);
      manager
        ..connected = true
        ..emit(state());
      await tester.pumpAndSettle();
      expect(promptRailStops(tester).count, 90);
    });
  });

  group('the keyboard pushes the transcript up', () {
    Future<ScrollPosition> pumpChat(
      WidgetTester tester,
      ValueListenable<double> keyboardInset, {
      required bool embedded,
    }) async {
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            timeline: AcpTimeline(
              entries: [
                for (var index = 0; index < 30; index++)
                  AcpMessageEntry(
                    order: index,
                    role: AcpMessageRole.agent,
                    messageId: 'message-$index',
                    content: [AcpTextContent('Response line $index ' * 4)],
                  ),
              ],
            ),
          ),
        ],
      );
      await tester.pumpWidget(
        _wrap(manager, embedded: embedded, keyboardInset: keyboardInset),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      final scrollable = find.descendant(
        of: find.byType(AcpMessageThread),
        matching: find.byType(Scrollable),
      );
      return tester.state<ScrollableState>(scrollable.first).position;
    }

    for (final embedded in [false, true]) {
      final where = embedded ? 'in a native window' : 'on its own screen';

      testWidgets('$where while it follows the newest output', (tester) async {
        final inset = ValueNotifier<double>(0);
        addTearDown(inset.dispose);
        final position = await pumpChat(tester, inset, embedded: embedded);
        expect(position.pixels, closeTo(position.maxScrollExtent, 1));

        final newest = find
            .textContaining('Response line 29', findRichText: true)
            .last;
        for (var step = 1; step <= 10; step++) {
          inset.value = step * 30.0;
          await tester.pump(const Duration(milliseconds: 16));
          // Each frame of the keyboard's rise already lays the newest line
          // out above the composer, rather than a frame later.
          expect(
            tester.getRect(newest).bottom,
            lessThanOrEqualTo(tester.getRect(find.byType(AcpComposer)).top),
          );
        }
      });

      testWidgets('$where after the reader left the live tail', (tester) async {
        final inset = ValueNotifier<double>(0);
        addTearDown(inset.dispose);
        final position = await pumpChat(tester, inset, embedded: embedded);
        await tester.drag(find.byType(AcpMessageThread), const Offset(0, 40));
        await tester.pumpAndSettle();
        expect(chatOffersLatest(tester), isTrue);
        final fromEnd = position.maxScrollExtent - position.pixels;
        expect(fromEnd, greaterThan(10));

        for (var step = 1; step <= 10; step++) {
          inset.value = step * 30.0;
          await tester.pump(const Duration(milliseconds: 16));
          expect(
            position.maxScrollExtent - position.pixels,
            closeTo(fromEnd, 0.5),
          );
        }
        // Closing the keyboard brings the same lines back down.
        inset.value = 0;
        await tester.pump();
        expect(
          position.maxScrollExtent - position.pixels,
          closeTo(fromEnd, 0.5),
        );
      });
    }
  });

  testWidgets('embedded long conversation mounts only its recent tail', (
    tester,
  ) async {
    final entries = <AcpTimelineEntry>[
      for (var index = 0; index < 200; index++)
        AcpMessageEntry(
          order: index,
          role: AcpMessageRole.agent,
          messageId: 'long-$index',
          content: [AcpTextContent('Long conversation response $index')],
        ),
    ];
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(timeline: AcpTimeline(entries: entries))],
    );

    await tester.pumpWidget(_wrap(manager, embedded: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final transcript = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(CustomScrollView),
    );
    expect(find.text('Long conversation response 199'), findsOneWidget);
    expect(find.text('Long conversation response 0'), findsNothing);
    expect(find.text('Earlier messages'), findsNothing);
    expect(tester.widget<CustomScrollView>(transcript).semanticChildCount, 200);
  });

  testWidgets(
    'embedded long conversation restores negative scroll position after remount',
    (tester) async {
      final entries = <AcpTimelineEntry>[
        for (var index = 0; index < 200; index++)
          AcpMessageEntry(
            order: index,
            role: AcpMessageRole.agent,
            messageId: 'long-retained-$index',
            content: [AcpTextContent('Long retained response $index ' * 4)],
          ),
      ];
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(timeline: AcpTimeline(entries: entries))],
      );
      AcpChatScrollState? retained;
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          onScrollChanged: (_, state) => retained = state,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final scrollable = find.descendant(
        of: find.byType(AcpMessageThread),
        matching: find.byType(Scrollable),
      );
      double pixels() =>
          tester.state<ScrollableState>(scrollable.first).position.pixels;
      for (var step = 0; step < 25; step++) {
        await tester.drag(find.byType(AcpMessageThread), const Offset(0, 420));
        await tester.pump();
        if (pixels() < -200) break;
      }
      expect(pixels(), lessThan(-200));
      expect(retained?.autoScroll, isFalse);
      final row = find.byKey(ValueKey(retained!.anchor!.childKey));
      final top = tester.getTopLeft(row).dy;

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          initialScrollState: retained,
          onScrollChanged: (_, state) => retained = state,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(tester.getTopLeft(row).dy, closeTo(top, 0.5));
    },
  );

  testWidgets('opens again far back without building what comes after', (
    tester,
  ) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          timeline: AcpTimeline(
            entries: [
              for (var index = 0; index < 300; index++)
                AcpMessageEntry(
                  order: index,
                  role: AcpMessageRole.agent,
                  messageId: 'reply-$index',
                  content: [AcpTextContent('Reply $index ' * (5 + index % 40))],
                ),
            ],
          ),
        ),
      ],
    );
    AcpChatScrollState? left;
    Future<void> show() async {
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          initialScrollState: left,
          onScrollChanged: (_, state) => left = state,
        ),
      );
      await tester.pumpAndSettle();
    }

    await show();
    final list = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(Scrollable),
    );
    double before() =>
        tester.state<ScrollableState>(list.first).position.extentBefore;
    for (var drag = 0; drag < 100 && before() > 0; drag++) {
      await tester.drag(list.first, const Offset(0, 500));
      await tester.pumpAndSettle();
    }
    final rows = chatRowsOnScreen(tester);
    expect(rows.keys.first, 'msg-0');

    await tester.pumpWidget(const SizedBox.shrink());
    final built = await countRowsBuilt(show);
    expect(chatRowsOnScreen(tester), rows);
    expect(built, lessThan(60));
  });

  testWidgets('embedded native chat restores scroll position after remount', (
    tester,
  ) async {
    final entries = <AcpTimelineEntry>[
      for (var index = 0; index < 40; index++)
        AcpMessageEntry(
          order: index,
          role: AcpMessageRole.agent,
          messageId: 'retained-$index',
          content: [AcpTextContent('Retained response $index ' * 5)],
        ),
    ];
    final manager = FakeAcpSessionManager(
      sessions: [fakeAcpSession(timeline: AcpTimeline(entries: entries))],
    );
    AcpChatScrollState? retained;
    await tester.pumpWidget(
      _wrap(
        manager,
        embedded: true,
        onScrollChanged: (_, state) => retained = state,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final scrollable = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(Scrollable),
    );
    final firstPosition = tester
        .state<ScrollableState>(scrollable.first)
        .position;
    expect(firstPosition.pixels, closeTo(firstPosition.maxScrollExtent, 1));
    firstPosition.jumpTo(firstPosition.maxScrollExtent);
    await tester.pump();
    await tester.drag(find.byType(AcpMessageThread), const Offset(0, 420));
    await tester.pump();
    expect(retained?.autoScroll, isFalse);
    final expectedOffset = retained!.offset;

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      _wrap(
        manager,
        embedded: true,
        initialScrollState: retained,
        onScrollChanged: (_, state) => retained = state,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final restoredScrollable = find.descendant(
      of: find.byType(AcpMessageThread),
      matching: find.byType(Scrollable),
    );
    final restoredPosition = tester
        .state<ScrollableState>(restoredScrollable.first)
        .position;

    final clampedOffset = expectedOffset.clamp(
      restoredPosition.minScrollExtent,
      restoredPosition.maxScrollExtent,
    );
    expect(restoredPosition.pixels, closeTo(clampedOffset, 1));
    expect(chatOffersLatest(tester), isTrue);
  });

  testWidgets(
    'embedded native chat preserves expanded paste and reading line across remount',
    (tester) async {
      final largePaste = List.generate(
        120,
        (index) =>
            '2026-12-05T18:55:${(index % 60).toString().padLeft(2, '0')}Z '
            'DEBUG acp.paste marker_line_$index details=ok',
      ).join('\n');
      final entries = <AcpTimelineEntry>[
        AcpMessageEntry(
          order: 0,
          role: AcpMessageRole.user,
          messageId: 'paste-msg',
          content: [
            const AcpTextContent('Inspect this log'),
            AcpTextContent(largePaste),
          ],
        ),
        for (var index = 1; index <= 6; index++)
          AcpMessageEntry(
            order: index,
            role: AcpMessageRole.agent,
            messageId: 'reply-$index',
            content: [AcpTextContent('Follow-up reply $index ' * 6)],
          ),
      ];
      final manager = FakeAcpSessionManager(
        sessions: [fakeAcpSession(timeline: AcpTimeline(entries: entries))],
      );
      AcpChatScrollState? retained;
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          onScrollChanged: (_, state) => retained = state,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Scroll to the collapsed paste and expand it.
      final toggleFinder = find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith(
              'acp-user-text-toggle-',
            ),
      );
      await tester.scrollUntilVisible(
        toggleFinder,
        -250,
        scrollable: find
            .descendant(
              of: find.byType(AcpMessageThread),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pump();
      await tester.tap(toggleFinder.first);
      await tester.pumpAndSettle();

      // Scroll inside the expanded paste until a mid-paste line is visible.
      final targetLine = find.textContaining('marker_line_60');
      await tester.scrollUntilVisible(
        targetLine,
        250,
        scrollable: find
            .descendant(
              of: find.byType(AcpMessageThread),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(targetLine, findsOneWidget);
      expect(retained?.expandedActivities, isNotEmpty);
      final expectedOffset = retained!.offset;

      // Unmount (switch to another chat) and remount with retained scroll state.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        _wrap(
          manager,
          embedded: true,
          initialScrollState: retained,
          onScrollChanged: (_, state) => retained = state,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final restoredPosition = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(AcpMessageThread),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      expect(restoredPosition.pixels, closeTo(expectedOffset, 1));
      expect(targetLine, findsOneWidget);
    },
  );

  testWidgets('a native window remounted on a top target keeps it through '
      'the keyboard', (tester) async {
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          timeline: AcpTimeline(
            entries: [
              for (var index = 0; index < 40; index++)
                AcpMessageEntry(
                  order: index,
                  role: AcpMessageRole.agent,
                  messageId: 'top-$index',
                  content: [AcpTextContent('Top response $index ' * 5)],
                ),
            ],
          ),
        ),
      ],
    );
    final inset = ValueNotifier<double>(0);
    addTearDown(inset.dispose);
    AcpChatScrollState? retained;
    Widget chat() => _wrap(
      manager,
      embedded: true,
      keyboardInset: inset,
      initialScrollState: retained,
      onScrollChanged: (_, state) => retained = state,
    );
    ScrollPosition position() => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(AcpMessageThread),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    await tester.pumpWidget(chat());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.drag(find.byType(AcpMessageThread), const Offset(0, 300));
    await tester.pump(const Duration(milliseconds: 300));
    await jumpToChatStart(tester);
    await tester.pumpAndSettle();
    expect(position().pixels, closeTo(position().minScrollExtent, 1));
    expect(retained?.targetAtTop, isTrue);

    // Switching native windows unmounts the chat; coming back restores it.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(chat());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final top = position().pixels;
    expect(top, closeTo(position().minScrollExtent, 1));

    inset.value = 300;
    await tester.pump();
    expect(position().pixels, closeTo(top, 0.5));
  });

  testWidgets('remote selection adds a visible composer attachment', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [fakeAcpSession()]),
        embedded: true,
        attachmentActionsBuilder: (_, _) => AcpComposerAttachmentActions(
          pickRemoteFiles: (_) async => [
            const AcpAttachmentCandidate.remoteFile(
              name: 'report.txt',
              remotePath: '/repo/report.txt',
              sizeBytes: 42,
              mimeType: 'text/plain',
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(findTooltip('Add to prompt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remote file (SFTP)'));
    await tester.pumpAndSettle();

    expect(find.text('report.txt'), findsOneWidget);
    expect(
      tester.widget<AcpComposer>(find.byType(AcpComposer)).useBottomSafeArea,
      isFalse,
    );
  });

  testWidgets('waiting for input takes priority over native working state', (
    tester,
  ) async {
    final session = fakeAcpSession(
      promptStatus: AcpPromptStatus.streaming,
      pendingWrites: [
        AcpPendingWrite(
          requestKey: 'write-1',
          sessionId: 'session-1',
          path: '/repo/file.dart',
          contentByteLength: 12,
          requestedAt: DateTime(2026),
        ),
      ],
    );
    await tester.pumpWidget(
      _wrap(FakeAcpSessionManager(sessions: [session]), embedded: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('waiting for input'), findsOneWidget);
    expect(find.text('agent is working'), findsNothing);
    expect(find.byType(AcpPermissionSurface), findsOneWidget);
  });

  testWidgets('two-finger tap without scaling does not pin a font override', (
    tester,
  ) async {
    final committed = <double>[];
    await tester.pumpWidget(
      _wrap(
        FakeAcpSessionManager(sessions: [fakeAcpSession()]),
        embedded: true,
        preferredFontSize: 14,
        onFontSizeCommitted: committed.add,
      ),
    );
    await tester.pumpAndSettle();

    final center = tester.getCenter(
      find.byType(TerminalPinchZoomGestureHandler),
    );
    final first = await tester.createGesture(pointer: 31);
    final second = await tester.createGesture(pointer: 32);
    await first.down(center - const Offset(30, 0));
    await second.down(center + const Offset(30, 0));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pump();

    expect(committed, isEmpty);
  });

  group('agent sign-in and sign-out', () {
    const agentLogin = AcpAuthMethod(
      id: 'agent-login',
      name: 'Agent login',
      description: 'Finish signing in from the agent.',
    );

    testWidgets('a sign-in-required session authenticates in place', (
      tester,
    ) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: key,
            status: AcpConnectionStatus.authenticationRequired,
            authMethods: const [agentLogin],
          ),
        ],
      );
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      expect(find.text('agent sign-in required'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
      await tester.pumpAndSettle();
      expect(find.text('sign in to Copilot CLI'), findsOneWidget);
      expect(find.text('Finish signing in from the agent.'), findsOneWidget);

      await tester.tap(find.text('Agent login'));
      await tester.pumpAndSettle();

      expect(manager.authenticatedMethodIds, ['agent-login']);
      expect(find.text('sign in to Copilot CLI'), findsNothing);
      expect(find.text('Signed in to Copilot CLI.'), findsOneWidget);
    });

    testWidgets(
      'a failed agent sign-in keeps the chooser open with the error',
      (tester) async {
        final key = fakeAcpKey();
        final gate = Completer<void>();
        final manager =
            FakeAcpSessionManager(
                sessions: [
                  fakeAcpSession(
                    key: key,
                    status: AcpConnectionStatus.authenticationRequired,
                    authMethods: const [agentLogin],
                  ),
                ],
              )
              ..authenticateSessionGate = gate
              ..authenticateSessionError = const AcpSessionError(
                kind: AcpSessionErrorKind.authenticationRequired,
                message: 'The agent rejected the request (-32603): Denied',
              );
        await tester.pumpWidget(_wrap(manager));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Agent login'));
        await tester.pump();

        expect(find.text('waiting for the agent'), findsOneWidget);
        expect(find.text('Cancel sign-in'), findsOneWidget);

        gate.complete();
        await tester.pumpAndSettle();
        expect(
          find.text('The agent rejected the request (-32603): Denied'),
          findsOneWidget,
        );
        expect(find.text('Agent login'), findsOneWidget);
      },
    );

    testWidgets('a reconnect that failed on sign-in offers the chooser', (
      tester,
    ) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: key,
            status: AcpConnectionStatus.failed,
            authMethods: const [agentLogin],
            error: const AcpSessionError(
              kind: AcpSessionErrorKind.authenticationRequired,
              message: 'The agent requires authentication.',
            ),
          ),
        ],
      );
      await tester.pumpWidget(
        _wrap(manager, connectOnMount: false, hasActiveSshSession: true),
      );
      await tester.pumpAndSettle();

      expect(find.text('agent sign-in required'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
      await tester.pumpAndSettle();

      expect(manager.reconnectChoosers, hasLength(1));
      expect(manager.reconnectChoosers.single, isNotNull);
    });

    testWidgets('signs out after confirmation when logout is advertised', (
      tester,
    ) async {
      final key = fakeAcpKey();
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            key: key,
            capabilities: const AcpAgentCapabilities(
              auth: AcpAuthCapabilities(logout: true),
            ),
          ),
        ],
      );
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sign out of Copilot CLI'));
      await tester.pumpAndSettle();
      expect(find.text('Sign out of Copilot CLI?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
      await tester.pumpAndSettle();

      expect(manager.loggedOut, [key.value]);
      expect(
        find.text(
          'Signed out of Copilot CLI. New sessions will ask you to '
          'sign in.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('hides sign-out when the agent does not advertise logout', (
      tester,
    ) async {
      final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text('Sign out of Copilot CLI'), findsNothing);
      expect(find.text('Stop session'), findsOneWidget);
    });
  });

  group('empty conversation zero state', () {
    testWidgets(
      'shows ready when you are for a fresh Antigravity session with an '
      'initial usage update and transitions to the thread on first turn',
      (tester) async {
        final key = fakeAcpKey(providerId: 'builtin:antigravity');
        final initial = fakeAcpSession(
          key: key,
          providerLabel: 'Antigravity',
        ).copyWith(usage: const AcpUsageUpdate(used: 0, size: 1048576));
        final manager = FakeAcpSessionManager(sessions: [initial]);
        await tester.pumpWidget(_wrap(manager, routeKey: key));
        await tester.pumpAndSettle();

        expect(find.text('ready when you are'), findsOneWidget);
        expect(find.text('Antigravity · …/project'), findsAtLeastNWidgets(1));
        expect(find.byType(AcpMessageThread), findsNothing);
        expect(find.byType(AcpUsageView), findsNothing);

        // Typing a draft into the composer keeps the zero state visible until
        // a turn actually enters the timeline.
        await tester.enterText(find.byType(TextField), 'Draft prompt');
        await tester.pumpAndSettle();
        expect(find.text('ready when you are'), findsOneWidget);
        expect(find.byType(AcpUsageView), findsNothing);

        // Once a turn arrives, the transcript and usage bar both appear.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              initial.copyWith(
                timeline: AcpTimeline(
                  entries: [
                    AcpMessageEntry(
                      order: 0,
                      role: AcpMessageRole.user,
                      content: const [AcpTextContent('Draft prompt')],
                    ),
                    AcpMessageEntry(
                      order: 1,
                      role: AcpMessageRole.agent,
                      content: const [AcpTextContent('Hello from Antigravity')],
                    ),
                  ],
                ),
                usage: const AcpUsageUpdate(used: 1200, size: 1048576),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('ready when you are'), findsNothing);
        expect(find.byType(AcpMessageThread), findsOneWidget);
        expect(find.byType(AcpUsageView), findsOneWidget);
        expect(find.text('1.2k / 1049k context'), findsOneWidget);
      },
    );

    testWidgets(
      'renders the thread when an empty session has usage and an error status',
      (tester) async {
        final key = fakeAcpKey(providerId: 'builtin:antigravity');
        final session = fakeAcpSession(
          key: key,
          providerLabel: 'Antigravity',
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.protocol,
            message: 'Session failed to start.',
          ),
        ).copyWith(usage: const AcpUsageUpdate(used: 0, size: 1048576));
        final manager = FakeAcpSessionManager(sessions: [session]);
        await tester.pumpWidget(_wrap(manager, routeKey: key));
        await tester.pumpAndSettle();

        expect(find.text('ready when you are'), findsNothing);
        expect(find.byType(AcpMessageThread), findsOneWidget);
        expect(find.text('Session failed to start.'), findsOneWidget);
        expect(find.byType(AcpUsageView), findsOneWidget);
      },
    );

    testWidgets(
      'renders the take-over status when an empty session has usage and a '
      'remote writer',
      (tester) async {
        final key = fakeAcpKey(providerId: 'builtin:antigravity');
        final session =
            fakeAcpSession(
              key: key,
              providerLabel: 'Antigravity',
              status: AcpConnectionStatus.detached,
            ).copyWith(
              attached: false,
              usage: const AcpUsageUpdate(used: 0, size: 1048576),
              transportState: MonkeyMuxAcpTransportState(
                status: MonkeyMuxAcpTransportStatus.heldElsewhere,
                bridgeId: key.bridgeId,
                lastDeliveredSequence: 0,
                writer: MonkeyMuxAcpRemoteWriter(
                  label: 'iPad',
                  lastActiveAt: DateTime(2026),
                  leaseLost: false,
                ),
              ),
            );
        final manager = FakeAcpSessionManager(sessions: [session]);
        await tester.pumpWidget(_wrap(manager, routeKey: key));
        await tester.pumpAndSettle();

        expect(find.text('ready when you are'), findsNothing);
        expect(find.byType(AcpMessageThread), findsOneWidget);
        expect(
          find.text('Earlier messages load when you take over.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'keeps the starting view steady without flashing the reattach banner '
      'when an empty existing session reconnects before history loads',
      (tester) async {
        final key = fakeAcpKey(providerId: 'builtin:codex');
        final initializing = fakeAcpSession(
          key: key,
          providerLabel: 'Codex',
          status: AcpConnectionStatus.initializing,
        );
        final manager = FakeAcpSessionManager(sessions: [initializing]);
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(manager, routeKey: key, embedded: true, connectOnMount: false),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('native-agent-starting')),
          findsOneWidget,
        );
        expect(find.text('resuming Codex'), findsOneWidget);
        expect(find.text('Reattaching to remote session…'), findsOneWidget);
        expect(find.text('reattaching session'), findsNothing);
        expect(find.text('Reconnecting to the agent…'), findsNothing);
        expect(find.byType(AcpMessageThread), findsNothing);

        // A transient transport reconnect before history loads must not tear
        // down the centered starting view to flash the banner and an empty
        // thread containing only the synthetic reconnecting status entry.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              initializing.copyWith(status: AcpConnectionStatus.reconnecting),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('native-agent-starting')),
          findsOneWidget,
        );
        expect(find.text('resuming Codex'), findsOneWidget);
        expect(find.text('Reattaching to remote session…'), findsOneWidget);
        expect(find.text('reattaching session'), findsNothing);
        expect(find.text('Reconnecting to the agent…'), findsNothing);
        expect(find.byType(AcpMessageThread), findsNothing);

        // Returning to initializing while history is still loading keeps the
        // exact same starting view without flickering.
        manager.emit(AcpSessionManagerState(sessions: [initializing]));
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('native-agent-starting')),
          findsOneWidget,
        );
        expect(find.text('resuming Codex'), findsOneWidget);
        expect(find.text('reattaching session'), findsNothing);
        expect(find.byType(AcpMessageThread), findsNothing);

        // Once replayed history arrives, transition straight into the thread.
        final loaded = initializing.copyWith(
          status: AcpConnectionStatus.ready,
          timeline: AcpTimeline(
            entries: [
              AcpMessageEntry(
                order: 0,
                role: AcpMessageRole.user,
                content: const [AcpTextContent('Ship the fix')],
              ),
              AcpMessageEntry(
                order: 1,
                role: AcpMessageRole.agent,
                content: const [AcpTextContent('Merged and verified.')],
              ),
            ],
          ),
        );
        manager.emit(AcpSessionManagerState(sessions: [loaded]));
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('native-agent-starting')),
          findsNothing,
        );
        expect(find.byType(AcpMessageThread), findsOneWidget);
        expect(find.text('Merged and verified.'), findsOneWidget);

        // A mid-session reconnect after history is loaded still keeps the
        // transcript visible and surfaces the reattaching banner.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              loaded.copyWith(status: AcpConnectionStatus.reconnecting),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('native-agent-starting')),
          findsNothing,
        );
        expect(find.byType(AcpMessageThread), findsOneWidget);
        expect(find.text('reattaching session'), findsOneWidget);
        expect(find.text('Reconnecting to the agent…'), findsOneWidget);
      },
    );
  });

  testWidgets(
    'opening quick selectors keeps the keyboard open and protects an empty '
    'composer from collapsing on keyboard dismiss',
    (tester) async {
      final keyboard = SystemKeyboardVisibilityController.instance
        ..debugSetVisible(visible: false);
      addTearDown(() => keyboard.debugSetVisible(visible: null));
      final manager = FakeAcpSessionManager(
        sessions: [
          fakeAcpSession(
            configOptions: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                category: 'model',
                currentValue: 'sonnet',
                options: [
                  AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                  AcpConfigValue(value: 'opus', name: 'Opus'),
                ],
              ),
            ],
          ),
        ],
      );
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('acp-composer-surface'));
      final composerField = find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      );
      bool composerFocused() =>
          tester.widget<TextField>(composerField).focusNode!.hasFocus;

      await _openComposer(tester);
      keyboard.debugSetVisible(visible: true);
      await tester.pump();
      final openHeight = tester.getSize(surface).height;
      expect(composerFocused(), isTrue);
      expect(tester.testTextInput.isVisible, isTrue);

      // Opening a quick selector must not drop focus or dismiss the keyboard.
      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      expect(find.text('Opus'), findsOneWidget);
      expect(composerFocused(), isTrue);
      expect(tester.testTextInput.isVisible, isTrue);

      // Dismissing the keyboard while inside a selector keeps it expanded.
      keyboard.debugSetVisible(visible: false);
      await tester.pumpAndSettle();
      expect(composerFocused(), isTrue);
      expect(tester.getSize(surface).height, openHeight);
      expect(find.text('Opus'), findsOneWidget);

      // Choosing a model applies it while keeping composer focus intact.
      await tester.tap(find.widgetWithText(MenuItemButton, 'Opus'));
      await tester.pumpAndSettle();
      expect(manager.configOptionSets, contains(('model', 'opus')));
      expect(composerFocused(), isTrue);

      // Reopen the keyboard and dismiss it outside any selector with an empty
      // draft: the composer now collapses.
      keyboard.debugSetVisible(visible: true);
      await tester.pump();
      keyboard.debugSetVisible(visible: false);
      await tester.pumpAndSettle();
      expect(composerFocused(), isFalse);
      expect(tester.getSize(surface).height, 55);
    },
  );

  for (final (outcome, stillQueued) in [
    (AcpSteeringOutcome.injected, true),
    (AcpSteeringOutcome.interrupted, true),
    (AcpSteeringOutcome.declined, true),
    (AcpSteeringOutcome.declined, false),
    (null, true),
    (null, false),
  ]) {
    testWidgets('chat steers a new draft: $outcome, queued: $stillQueued', (
      tester,
    ) async {
      final session = fakeAcpSession(promptStatus: AcpPromptStatus.streaming)
          .copyWith(
            activeTurnToken: 7,
            initialization: outcome == AcpSteeringOutcome.interrupted
                ? const AcpInitializeResult(protocolVersion: 1)
                : const AcpInitializeResult(
                    protocolVersion: 1,
                    meta: {'steering': true},
                  ),
          );
      final manager = _SteeringChatManager(
        session,
        outcome,
        stillQueued: stillQueued,
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(
        _wrap(
          manager,
          overrides: [
            settingsServiceProvider.overrideWithValue(MemorySettingsService()),
          ],
        ),
      );
      await tester.pumpAndSettle();

      final field = find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'change direction');
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(findTooltip('Queue message')),
      );
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.text('Steer now')));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(manager.sentPromptKeys, [session.key]);
      expect(
        (manager.sentPrompts.single.single as AcpTextContent).text,
        'change direction',
      );
      expect(manager.steered.single.$1, session.key);
      expect(manager.steered.single.$2, isNotEmpty);
      expect(manager.steered.single.$3, 7);
      expect(
        find.text(
          'This turn couldn’t take the message. It will send in queue order.',
        ),
        stillQueued &&
                (outcome == AcpSteeringOutcome.declined || outcome == null)
            ? findsOneWidget
            : findsNothing,
      );
    });
  }

  for (final (nextStatus, nextTurnToken, queueOnPrompt, expectsNotice) in [
    (AcpPromptStatus.streaming, 8, true, true),
    (AcpPromptStatus.idle, 7, false, false),
  ]) {
    testWidgets('chat slow steer fallback notice when turn moves to $nextStatus '
        '(queued: $queueOnPrompt)', (tester) async {
      final started = Completer<void>();
      final gate = Completer<void>();
      final session =
          fakeAcpSession(
            promptStatus: AcpPromptStatus.streaming,
            capabilities: const AcpAgentCapabilities(
              prompt: AcpPromptCapabilities(embeddedContext: true),
            ),
          ).copyWith(
            activeTurnToken: 7,
            initialization: const AcpInitializeResult(
              protocolVersion: 1,
              agentCapabilities: AcpAgentCapabilities(
                prompt: AcpPromptCapabilities(embeddedContext: true),
              ),
              meta: {'steering': true},
            ),
          );
      final manager = _SteeringChatManager(
        session,
        AcpSteeringOutcome.injected,
        stillQueued: queueOnPrompt,
        queueOnPrompt: queueOnPrompt,
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(
        _wrap(
          manager,
          attachmentActionsBuilder: (_, _) => AcpComposerAttachmentActions(
            pickFiles: (_) async => [
              AcpAttachmentCandidate.localFile(
                name: 'note.txt',
                mimeType: 'text/plain',
                sizeBytes: 5,
                openRead: () async* {
                  if (!started.isCompleted) started.complete();
                  await gate.future;
                  yield const <int>[104, 101, 108, 108, 111];
                },
              ),
            ],
          ),
          overrides: [
            settingsServiceProvider.overrideWithValue(MemorySettingsService()),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Add to prompt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose file'));
      await tester.pumpAndSettle();

      final gesture = await tester.startGesture(
        tester.getCenter(findTooltip('Queue message')),
      );
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.text('Steer now')));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      await started.future;

      manager.emit(
        AcpSessionManagerState(
          sessions: [
            session.copyWith(
              promptStatus: nextStatus,
              activeTurnToken: nextTurnToken,
            ),
          ],
        ),
      );
      await tester.pump();
      gate.complete();
      await tester.pump();
      // StreamIterator.cancel() at EOF returns Future._nullFuture in the root
      // zone, so flush one real microtask turn before settling the widget tree.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();

      expect(manager.sentPromptKeys, [session.key]);
      expect(manager.steered, isEmpty);
      expect(
        find.text(
          'This turn couldn’t take the message. It will send in queue order.',
        ),
        expectsNotice ? findsOneWidget : findsNothing,
      );
    });
  }

  testWidgets(
    'in-flight steer does not submit to the outgoing chat during agent handoff',
    (tester) async {
      final key = fakeAcpKey();
      final uploadStarted = Completer<void>();
      final uploadGate = Completer<void>();
      final handoffStarted = Completer<void>();
      final handoffGate = Completer<void>();
      final session =
          fakeAcpSession(
            key: key,
            promptStatus: AcpPromptStatus.streaming,
            capabilities: const AcpAgentCapabilities(
              loadSession: true,
              prompt: AcpPromptCapabilities(embeddedContext: true),
            ),
            timeline: fakeAcpTimeline('What we said so far'),
            configOptions: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                currentValue: 'sonnet',
                category: 'model',
                options: [
                  AcpConfigValue(value: 'sonnet', name: 'Sonnet'),
                  AcpConfigValue(value: 'opus', name: 'Opus'),
                ],
              ),
            ],
          ).copyWith(
            activeTurnToken: 1,
            initialization: const AcpInitializeResult(
              protocolVersion: 1,
              agentCapabilities: AcpAgentCapabilities(
                loadSession: true,
                prompt: AcpPromptCapabilities(embeddedContext: true),
              ),
              meta: {'steering': true},
            ),
          );
      final manager = _HandoffManager(
        sessions: [session],
        startStarted: handoffStarted,
        startGate: handoffGate,
      );
      final taken = fakeAcpKey(
        providerId: AcpBuiltinProviderIds.codex,
        bridgeId: 'bridge-2',
        acpSessionId: 'codex-session-1',
      );
      manager.handOffResults.add(AcpSessionLaunchStarted(taken));
      addTearDown(manager.dispose);

      final opened = <AcpSessionKey>[];
      final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
      await tester.pumpWidget(
        _wrap(
          manager,
          routeKey: key,
          embedded: true,
          onSessionChanged: opened.add,
          onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
          attachmentActionsBuilder: (_, _) => AcpComposerAttachmentActions(
            pickFiles: (_) async => [
              AcpAttachmentCandidate.localFile(
                name: 'note.txt',
                mimeType: 'text/plain',
                sizeBytes: 5,
                openRead: () async* {
                  if (!uploadStarted.isCompleted) uploadStarted.complete();
                  await uploadGate.future;
                  yield const <int>[104, 101, 108, 108, 111];
                },
              ),
            ],
          ),
          overrides: _handoffOverrides(manager, _handoffAgents),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Add to prompt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose file'));
      await tester.pumpAndSettle();
      final field = find.descendant(
        of: find.byType(AcpComposer),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, 'keep for handoff');
      await tester.pump();

      final gesture = await tester.startGesture(
        tester.getCenter(findTooltip('Queue message')),
      );
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.text('Steer now')));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      await uploadStarted.future;

      // Active turn ends while the attachment is still being prepared, allowing
      // the user to start an agent handoff.
      manager.emit(
        AcpSessionManagerState(
          sessions: [session.copyWith(promptStatus: AcpPromptStatus.idle)],
        ),
      );
      await tester.pump();

      await tester.tap(findTooltip('Change model'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex'));
      await tester.pump();
      await handoffStarted.future;

      // Upload settles after handoff began but before the replacement opens.
      uploadGate.complete();
      await tester.pump();
      await tester.pump();

      final composer = tester
          .widget<AcpComposer>(find.byType(AcpComposer))
          .controller;
      expect(manager.sentPrompts, isEmpty);
      expect(composer.text, 'keep for handoff');
      expect(composer.attachments, hasLength(1));
      expect(composer.error, isNull);

      handoffGate.complete();
      await tester.pumpAndSettle();

      expect(manager.sentPrompts, isEmpty);
      expect(rekeyed, [(key, taken)]);
      expect(opened, isEmpty);
      expect(composer.sessionKey, taken);
      expect(composer.text, 'keep for handoff');
      expect(composer.attachments, hasLength(1));
    },
  );

  testWidgets('queued messages can be edited in-place and cancelled from the '
      'chat screen', (tester) async {
    final builder = AcpTimelineBuilder()
      ..appendLocalUserPrompt(const [AcpTextContent('active prompt')]);
    final firstId = builder.appendLocalUserPrompt(const [
      AcpTextContent('first queued'),
    ], queued: true);
    final secondId = builder.appendLocalUserPrompt(const [
      AcpTextContent('second queued'),
    ], queued: true);
    final manager = FakeAcpSessionManager(
      sessions: [
        fakeAcpSession(
          promptStatus: AcpPromptStatus.streaming,
          timeline: builder.snapshot(),
        ),
      ],
    );
    await tester.pumpWidget(_wrap(manager));
    await tester.pumpAndSettle();

    expect(find.text('2 queued'), findsOneWidget);
    expect(find.text('first queued'), findsOneWidget);
    expect(find.text('second queued'), findsNothing);

    // Expand the queued stack to inspect and manage individual messages.
    await tester.tap(find.byKey(const ValueKey('acp-queued-stack-header')));
    await tester.pumpAndSettle();

    expect(find.text('first queued'), findsOneWidget);
    expect(find.text('second queued'), findsOneWidget);

    // Edit the first queued message in-place.
    await tester.tap(findTooltip('Edit queued message').first);
    await tester.pumpAndSettle();

    expect(find.text('Editing queued message'), findsOneWidget);
    expect(find.text('editing'), findsOneWidget);
    final composerField = find.descendant(
      of: find.byType(AcpComposer),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(composerField).controller!.text,
      'first queued',
    );

    await tester.enterText(composerField, 'first queued updated');
    await tester.pump();
    await tester.tap(findTooltip('Save edit'));
    await tester.pumpAndSettle();

    // Replaced in-place without sending a second copy.
    expect(manager.sentPrompts, isEmpty);
    expect(manager.replacedQueued, hasLength(1));
    expect(manager.replacedQueued.single.id, firstId);
    expect(find.text('first queued'), findsNothing);
    expect(find.text('first queued updated'), findsOneWidget);
    expect(find.text('second queued'), findsOneWidget);
    expect(find.text('Editing queued message'), findsNothing);

    // Cancel the second queued message.
    await tester.tap(findTooltip('Cancel queued message').last);
    await tester.pumpAndSettle();
    expect(manager.cancelledQueuedIds, [secondId]);
    expect(find.text('second queued'), findsNothing);
    expect(find.text('first queued updated'), findsOneWidget);
  });

  group('floating composer and expanders over transcript', () {
    AcpSessionState longSessionWithActivity() =>
        fakeAcpSession(
          timeline: AcpTimeline(
            entries: [
              for (var i = 0; i < 30; i++)
                AcpMessageEntry(
                  order: i,
                  role: i.isEven ? AcpMessageRole.user : AcpMessageRole.agent,
                  messageId: 'float-$i',
                  content: [
                    AcpTextContent('Floating transcript entry $i ' * 3),
                  ],
                ),
            ],
          ),
        ).copyWith(
          childStates: const {
            'scout': (
              status: 'running',
              title: 'Background review',
              description: 'Explore',
              canCancel: true,
              stopping: false,
            ),
          },
        );

    for (final embedded in [true, false]) {
      final mode = embedded ? 'embedded native window' : 'standalone screen';

      testWidgets(
        '$mode scrolls transcript behind floating expander and composer while '
        'clearing them at the bottom',
        (tester) async {
          const size = Size(390, 800);
          const bottomSafeArea = 34.0;
          tester.view
            ..physicalSize = size
            ..devicePixelRatio = 1;
          final manager = FakeAcpSessionManager(
            sessions: [longSessionWithActivity()],
          );
          addTearDown(() {
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio();
            manager.dispose();
          });

          await tester.pumpWidget(
            _wrap(
              manager,
              embedded: embedded,
              mediaPadding: const EdgeInsets.only(bottom: bottomSafeArea),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();

          final scrollViewRect = tester.getRect(find.byType(CustomScrollView));
          double overlayHeight() => tester
              .widget<AcpMessageThread>(find.byType(AcpMessageThread))
              .bottomOverlayInset;
          final initialHeight = overlayHeight();
          final activityRect = tester.getRect(
            find.byType(AcpOngoingActivityBar),
          );
          final composerRect = tester.getRect(find.byType(AcpComposer));

          // The scroll viewport runs all the way to the bottom behind the
          // floating activity expander, composer, and safe area.
          expect(scrollViewRect.bottom, closeTo(size.height, 0.5));
          expect(scrollViewRect.bottom, greaterThan(activityRect.top));
          expect(
            scrollViewRect.bottom,
            greaterThanOrEqualTo(composerRect.bottom),
          );
          if (!embedded) {
            expect(
              composerRect.bottom,
              closeTo(size.height - bottomSafeArea, 0.5),
            );
          }

          // At the bottom of the thread, the newest entry sits clear above the
          // floating activity expander and composer.
          final newest = find
              .textContaining(
                'Floating transcript entry 29',
                findRichText: true,
              )
              .last;
          expect(
            tester.getRect(newest).bottom,
            lessThanOrEqualTo(activityRect.top),
          );

          // Scrolling up moves newer entries down behind the floating controls
          // and keeps the prompt rail clear above the activity expander.
          await tester.drag(
            find.byType(CustomScrollView),
            const Offset(0, 120),
          );
          await tester.pumpAndSettle();

          expect(tester.getRect(newest).bottom, greaterThan(activityRect.top));
          expect(
            overlayHeight(),
            initialHeight,
            reason: 'The prompt rail must not make the composer taller.',
          );
          expect(chatOffersLatest(tester), isTrue);
          final railRect = tester.getRect(promptRail);
          expect(railRect.center.dx, greaterThan(composerRect.center.dx));
          expect(railRect.bottom, lessThan(activityRect.top));
          // The way back stays up while the reader is away from the latest.
          await tester.pump(const Duration(seconds: 4));
          expect(promptRailShows(tester), isTrue);
          await tester.tapAt(latestLine(tester));
          await tester.pumpAndSettle();
          expect(chatOffersLatest(tester), isFalse);
          expect(
            tester.getRect(newest).bottom,
            lessThanOrEqualTo(activityRect.top),
          );
        },
      );
    }

    testWidgets('messages paint through the gap below the floating composer', (
      tester,
    ) async {
      const screen = Size(390, 800);
      const capture = ValueKey('chat-capture');
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final manager = FakeAcpSessionManager(
        sessions: [longSessionWithActivity()],
      );
      addTearDown(manager.dispose);
      tester.view
        ..physicalSize = screen
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        RepaintBoundary(
          key: capture,
          child: _wrap(
            manager,
            mediaPadding: const EdgeInsets.only(bottom: 34),
            overrides: [databaseProvider.overrideWithValue(db)],
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Check actual paint. A clipped transcript can have the same scroll
      // extent and row positions as one visible through the safe area.
      Future<Uint8List> bottomStrip() async {
        final bytes = await tester.runAsync(() async {
          final image = await captureImage(tester.element(find.byKey(capture)));
          try {
            final data = (await image.toByteData())!.buffer.asUint8List();
            return data.sublist((image.height - 24) * image.width * 4);
          } finally {
            image.dispose();
          }
        });
        return bytes!;
      }

      final viewport = find.byType(CustomScrollView);
      await tester.drag(viewport, const Offset(0, 180));
      await tester.pumpAndSettle();
      final before = await bottomStrip();
      final scroll = tester
          .state<ScrollableState>(
            find
                .descendant(of: viewport, matching: find.byType(Scrollable))
                .first,
          )
          .position;
      scroll.jumpTo(scroll.pixels - 16);
      await tester.pumpAndSettle();
      expect(
        listEquals(await bottomStrip(), before),
        isFalse,
        reason:
            'Scrolling must change the visible transcript below the composer.',
      );
    });

    testWidgets(
      'expanding and collapsing the activity bar keeps the newest line anchored',
      (tester) async {
        final manager = FakeAcpSessionManager(
          sessions: [longSessionWithActivity()],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrap(manager, embedded: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final scrollable = find.descendant(
          of: find.byType(AcpMessageThread),
          matching: find.byType(Scrollable),
        );
        final position = tester
            .state<ScrollableState>(scrollable.first)
            .position;
        final panel = find.byType(AcpOngoingActivityBar);
        final newest = find
            .textContaining('Floating transcript entry 29', findRichText: true)
            .last;

        // While following tail, expanding keeps the newest entry clear above
        // the expanded bar in the same frame.
        final collapsedHeight = tester.getSize(panel).height;
        await tester.tap(find.textContaining('1 subagent'));
        await tester.pump();
        expect(tester.getSize(panel).height, greaterThan(collapsedHeight));
        expect(
          tester.getRect(newest).bottom,
          lessThanOrEqualTo(tester.getRect(panel).top),
        );

        // Collapse again and scroll up off the tail.
        await tester.tap(find.textContaining('1 subagent'));
        await tester.pumpAndSettle();
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 140));
        await tester.pumpAndSettle();
        final fromEnd = position.maxScrollExtent - position.pixels;
        expect(fromEnd, greaterThan(50));

        // Expanding and collapsing while scrolled up preserves distance from
        // the unobscured bottom edge.
        await tester.tap(find.textContaining('1 subagent'));
        await tester.pump();
        expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
        await tester.tap(find.textContaining('1 subagent'));
        await tester.pump();
        expect(position.maxScrollExtent - position.pixels, closeTo(fromEnd, 1));
      },
    );

    testWidgets(
      'transparent gutters pass scrolls to the transcript while the opaque '
      'composer surface blocks taps from reaching hidden rows',
      (tester) async {
        const size = Size(1200, 800);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(size);
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              timeline: AcpTimeline(
                entries: [
                  for (var i = 0; i < 25; i++) ...[
                    AcpMessageEntry(
                      order: i * 2,
                      role: AcpMessageRole.user,
                      messageId: 'hit-u-$i',
                      content: [AcpTextContent('Question $i')],
                    ),
                    AcpToolCallEntry(
                      toolCallId: 'tool-$i',
                      order: i * 2 + 1,
                      title: 'Tool action $i',
                      status: AcpToolStatus.completed,
                      content: [
                        AcpToolContentBlock(
                          content: AcpTextContent('Hidden tool output $i'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(manager, size: size, embedded: true, preferredFontSize: 8),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final scrollable = find.descendant(
          of: find.byType(AcpMessageThread),
          matching: find.byType(Scrollable),
        );
        final position = tester
            .state<ScrollableState>(scrollable.first)
            .position;
        final composerSurface = tester.getRect(
          find.byKey(const ValueKey('acp-composer-surface')),
        );
        // Wide layout has a generous transparent gutter to the left of the
        // floating composer.
        expect(composerSurface.left, greaterThan(40));

        // Dragging vertically in the transparent gutter beside the composer
        // scrolls the transcript behind it.
        final beforeDrag = position.pixels;
        expect(beforeDrag, greaterThan(100));
        await tester.dragFrom(
          Offset(composerSurface.left / 2, composerSurface.center.dy),
          const Offset(0, 120),
        );
        await tester.pumpAndSettle();
        expect(position.pixels, lessThan(beforeDrag - 20));

        // Scroll so a collapsed tool card sits directly behind the composer
        // surface, then tap empty space inside the composer surface and verify
        // the hidden tool card does not expand.
        final hiddenTool = find.text('Tool action 24').last;
        final hiddenRect = tester.getRect(hiddenTool);
        position.jumpTo(
          (position.pixels + (hiddenRect.center.dy - composerSurface.center.dy))
              .clamp(position.minScrollExtent, position.maxScrollExtent),
        );
        await tester.pump();
        final alignedToolRect = tester.getRect(hiddenTool);
        expect(alignedToolRect.center.dy, greaterThan(composerSurface.top));
        expect(alignedToolRect.center.dy, lessThan(composerSurface.bottom));
        expect(find.text('Hidden tool output 24'), findsNothing);
        // Tap inside the composer's bottom-center toolbar dead space right over
        // the hidden tool card (bottom of surface avoids focusing the TextField
        // at the top while still overlapping the tool card).
        await tester.tapAt(
          Offset(composerSurface.center.dx, alignedToolRect.center.dy),
        );
        await tester.pumpAndSettle();
        expect(find.text('Hidden tool output 24'), findsNothing);

        // The prompt rail stands in the gutter beside the reading column.
        final rail = tester.getRect(promptRail);
        expect(rail.left, greaterThan(composerSurface.right));

        // The exposed transcript next to it is still interactive.
        position.jumpTo(
          position.pixels + tester.getCenter(hiddenTool).dy - rail.center.dy,
        );
        await tester.pump();
        expect(tester.getCenter(hiddenTool).dx, lessThan(rail.left));
        expect(tester.getCenter(hiddenTool).dy, closeTo(rail.center.dy, 1));
        await tester.tap(hiddenTool);
        await tester.pumpAndSettle();
        expect(
          find.text('Hidden tool output 24', findRichText: true),
          findsWidgets,
        );
      },
    );

    testWidgets(
      'space beside the suggestion chips passes scrolls to the transcript',
      (tester) async {
        const size = Size(1200, 800);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(size);
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              timeline: AcpTimeline(
                entries: [
                  for (var i = 0; i < 40; i++)
                    AcpMessageEntry(
                      order: i,
                      role: i.isEven
                          ? AcpMessageRole.user
                          : AcpMessageRole.agent,
                      messageId: 'chips-$i',
                      content: [AcpTextContent('Transcript entry $i ' * 3)],
                    ),
                ],
              ),
            ).copyWith(
              promptSuggestions: const [
                AcpPromptSuggestion(prompt: [AcpTextContent('Open a PR')]),
              ],
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(manager, size: size, embedded: true, preferredFontSize: 8),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final position = tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(AcpMessageThread),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position;
        final chip = tester.getRect(find.byType(ActionChip));
        final composer = tester.getRect(
          find.byKey(const ValueKey('acp-composer-surface')),
        );
        // A wide layout: a gutter before the chip, and the rest of the row
        // after it is empty.
        expect(chip.left, greaterThan(40));
        expect(composer.right - chip.right, greaterThan(40));

        for (final dx in [chip.left / 2, (chip.right + composer.right) / 2]) {
          final before = position.pixels;
          expect(before, greaterThan(100));
          await tester.dragFrom(
            Offset(dx, chip.center.dy),
            const Offset(0, 60),
          );
          await tester.pumpAndSettle();
          expect(
            position.pixels,
            lessThan(before - 20),
            reason: 'a drag at x=$dx should scroll the transcript',
          );
        }
      },
    );

    testWidgets(
      'the gap below a pending permission card passes scrolls to the transcript',
      (tester) async {
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              timeline: AcpTimeline(
                entries: [
                  for (var i = 0; i < 40; i++)
                    AcpMessageEntry(
                      order: i,
                      role: i.isEven
                          ? AcpMessageRole.user
                          : AcpMessageRole.agent,
                      messageId: 'pending-gap-$i',
                      content: [AcpTextContent('Transcript entry $i ' * 3)],
                    ),
                ],
              ),
              pendingPermissions: [
                AcpPendingPermission(
                  requestKey: 'req-gap',
                  sessionId: 'session-1',
                  toolCallId: 'tool-gap',
                  options: const [
                    AcpPermissionOption(
                      id: 'allow-1',
                      name: 'Allow once',
                      kind: AcpPermissionOptionKind.allowOnce,
                    ),
                  ],
                  requestedAt: DateTime(2026),
                ),
              ],
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrap(manager, embedded: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final position = tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(AcpMessageThread),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position;
        final panel = tester.getRect(find.byType(AcpPermissionSurface));
        final card = tester.getRect(
          find
              .descendant(
                of: find.byType(AcpPermissionSurface),
                matching: find.byType(AcpFloatingSurface),
              )
              .first,
        );
        // The panel keeps a gap under its last card.
        expect(panel.bottom - card.bottom, greaterThanOrEqualTo(6));

        final before = position.pixels;
        expect(before, greaterThan(100));
        await tester.dragFrom(
          Offset(card.center.dx, (card.bottom + panel.bottom) / 2),
          const Offset(0, 60),
        );
        await tester.pumpAndSettle();
        expect(position.pixels, lessThan(before - 20));
      },
    );

    testWidgets(
      'a tool card the dock covers is hidden from screen readers and scrolls '
      'clear of the dock when one asks for it',
      (tester) async {
        const size = Size(1200, 800);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.binding.setSurfaceSize(size);
        final semantics = tester.ensureSemantics();
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              timeline: AcpTimeline(
                entries: [
                  for (var i = 0; i < 25; i++) ...[
                    AcpMessageEntry(
                      order: i * 2,
                      role: AcpMessageRole.user,
                      messageId: 'a11y-u-$i',
                      content: [AcpTextContent('Question $i')],
                    ),
                    AcpToolCallEntry(
                      toolCallId: 'a11y-tool-$i',
                      order: i * 2 + 1,
                      title: 'Tool action $i',
                      status: AcpToolStatus.completed,
                      content: [
                        AcpToolContentBlock(
                          content: AcpTextContent('Tool output $i'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ).copyWith(
              childStates: const {
                'scout': (
                  status: 'running',
                  title: 'Background review',
                  description: 'Explore',
                  canCancel: true,
                  stopping: false,
                ),
              },
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(manager, size: size, embedded: true, preferredFontSize: 8),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final thread = find.byType(AcpMessageThread);
        double dockTop() =>
            tester.getRect(thread).bottom -
            tester.widget<AcpMessageThread>(thread).bottomOverlayInset;
        Finder card(int index) =>
            find.bySemanticsLabel(RegExp('^Tool action $index,'));
        bool hidden(Finder finder) =>
            tester.semantics.find(finder).flagsCollection.isHidden;

        // Scroll away from the tail, then place the last card behind the dock.
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
        await tester.pumpAndSettle();
        final position = Scrollable.of(tester.element(card(24))).position;
        position.jumpTo(
          position.pixels + tester.getRect(card(24)).top - dockTop() - 16,
        );
        await tester.pumpAndSettle();
        expect(tester.getRect(card(24)).top, greaterThan(dockTop()));
        expect(
          tester.getRect(card(24)).bottom,
          lessThan(tester.getRect(thread).bottom),
        );
        expect(tester.getRect(card(23)).bottom, lessThan(dockTop()));

        expect(hidden(card(24)), isTrue);
        expect(hidden(card(23)), isFalse);
        expect(hidden(find.byType(AcpComposer)), isFalse);
        expect(
          tester.semantics.find(find.byType(TextField)).rect.isEmpty,
          isFalse,
        );

        // The boundary follows the dock when it grows.
        final collapsedDockTop = dockTop();
        await tester.tap(find.textContaining('1 subagent'));
        await tester.pump();
        expect(dockTop(), lessThan(collapsedDockTop - 20));
        expect(tester.getRect(card(24)).top, greaterThan(dockTop()));
        expect(tester.getRect(card(24)).top, lessThan(collapsedDockTop));
        expect(hidden(card(24)), isTrue);

        // A screen reader that focuses the covered card asks for it to be
        // shown. It lands above the dock, not behind it.
        tester.semantics.showOnScreen(
          find.semantics.byLabel(RegExp('^Tool action 24,')),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getRect(card(24)).bottom,
          lessThanOrEqualTo(dockTop() + 0.5),
        );
        expect(hidden(card(24)), isFalse);
        semantics.dispose();
      },
    );

    testWidgets('the unread pill stays above the dock in a short chat', (
      tester,
    ) async {
      // A phone in landscape with its keyboard up: the dock leaves less
      // room above it than the digest's two lines want.
      const size = Size(320, 120);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.binding.setSurfaceSize(size);
      final key = fakeAcpKey();
      final source = Object();
      final registry = AcpLastSeenRegistry();
      final seen = [
        AcpMessageEntry(
          role: AcpMessageRole.user,
          order: 1,
          content: const [AcpTextContent('Check the dock')],
        ),
        AcpMessageEntry(
          role: AcpMessageRole.agent,
          order: 2,
          content: const [AcpTextContent('Looking.')],
        ),
      ];
      Future<void> mount(FakeAcpSessionManager manager) async {
        addTearDown(manager.dispose);
        await tester.pumpWidget(
          _wrap(
            manager,
            size: size,
            embedded: true,
            connectOnMount: false,
            overrides: [
              acpLastSeenRegistryProvider.overrideWithValue(registry),
            ],
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      await mount(
        FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: key,
              timeline: AcpTimeline(source: source, entries: seen),
            ),
          ],
        ),
      );
      // Leave, so the last-seen anchor is kept, then come back to enough
      // unread work that its digest needs more than one line.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      await mount(
        FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: key,
              timeline: AcpTimeline(
                source: source,
                entries: [
                  ...seen,
                  for (var i = 3; i < 20; i++)
                    AcpMessageEntry(
                      role: AcpMessageRole.agent,
                      order: i,
                      content: [AcpTextContent('New reply $i while away.')],
                    ),
                  for (final (i, kind) in const [
                    AcpToolKind.edit,
                    AcpToolKind.execute,
                    AcpToolKind.read,
                    AcpToolKind.search,
                  ].indexed)
                    AcpToolCallEntry(
                      toolCallId: 'away-tool-$i',
                      order: 20 + i,
                      title: 'Tool $i',
                      toolKind: kind,
                      status: AcpToolStatus.completed,
                    ),
                ],
              ),
            ),
          ],
        ),
      );

      final thread = find.byType(AcpMessageThread);
      final dockTop =
          tester.getRect(thread).bottom -
          tester.widget<AcpMessageThread>(thread).bottomOverlayInset;
      final pill = tester.getRect(
        find.byKey(const ValueKey('acp-unread-digest-surface')),
      );
      expect(pill.bottom, lessThanOrEqualTo(dockTop));
      expect(tester.takeException(), isNull);
    });

    test(
      'resolveFloatingChatBottomSafeInset hugs iOS home indicator and Android '
      'gesture bar while preserving 3-button navigation clearance',
      () {
        // Face ID iPhone / iPhone Duo portrait (34 pt) → 8 pt SafeArea + 8 pt
        // composer margin = 16 pt total clearance from the bottom edge.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 34),
              viewPadding: EdgeInsets.only(bottom: 34),
            ),
            platform: TargetPlatform.iOS,
          ),
          8,
        );
        // iOS landscape (21 pt) and iPad (20 pt) stay at 16 pt total too.
        for (final inset in [20.0, 21.0]) {
          expect(
            resolveFloatingChatBottomSafeInset(
              MediaQueryData(
                padding: EdgeInsets.only(bottom: inset),
                viewPadding: EdgeInsets.only(bottom: inset),
              ),
              platform: TargetPlatform.iOS,
            ),
            8,
          );
        }
        // Keyboard reveal rides smoothly: composer stays at 16 pt while the
        // keyboard climbs the bottom 8 pt, then lifts 1:1 with 8 pt gap.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 30),
              viewPadding: EdgeInsets.only(bottom: 34),
            ),
            platform: TargetPlatform.iOS,
          ),
          4,
        );
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 26),
              viewPadding: EdgeInsets.only(bottom: 34),
            ),
            platform: TargetPlatform.iOS,
          ),
          0,
        );
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(viewPadding: EdgeInsets.only(bottom: 34)),
            platform: TargetPlatform.iOS,
          ),
          0,
        );

        // Android gesture navigation (24 dp with edge back-gesture insets)
        // trims to 16 dp total clearance.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 24),
              viewPadding: EdgeInsets.only(bottom: 24),
              systemGestureInsets: EdgeInsets.fromLTRB(24, 0, 24, 32),
            ),
            platform: TargetPlatform.android,
          ),
          8,
        );

        // The Android tablet handle can sit higher than on a phone.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              size: Size(1200, 853),
              padding: EdgeInsets.only(bottom: 24),
              viewPadding: EdgeInsets.only(bottom: 24),
              systemGestureInsets: EdgeInsets.fromLTRB(24, 0, 24, 32),
            ),
            platform: TargetPlatform.android,
          ),
          24,
        );

        // A short bottom inset with no back-gesture insets may be a compact
        // button bar, so it keeps its full clearance too.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 24),
              viewPadding: EdgeInsets.only(bottom: 24),
            ),
            platform: TargetPlatform.android,
          ),
          24,
        );

        // Android 3-button navigation keeps full system bar clearance even
        // mid-keyboard-animation when padding.bottom drops temporarily.
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 48),
              viewPadding: EdgeInsets.only(bottom: 48),
            ),
            platform: TargetPlatform.android,
          ),
          48,
        );
        expect(
          resolveFloatingChatBottomSafeInset(
            const MediaQueryData(
              padding: EdgeInsets.only(bottom: 18),
              viewPadding: EdgeInsets.only(bottom: 48),
            ),
            platform: TargetPlatform.android,
          ),
          18,
        );
      },
    );

    testWidgets(
      'standalone iOS chat tucks floating composer 16 pt from the bottom edge '
      'above the home indicator and preserves focus when the keyboard opens',
      (tester) async {
        const size = Size(390, 800);
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1;
        final manager = FakeAcpSessionManager(
          sessions: [longSessionWithActivity()],
        );
        final keyboardInset = ValueNotifier<double>(0);
        addTearDown(() {
          keyboardInset.dispose();
          tester.view
            ..resetPhysicalSize()
            ..resetDevicePixelRatio();
          manager.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            manager,
            theme: ThemeData(platform: TargetPlatform.iOS),
            mediaPadding: const EdgeInsets.only(bottom: 34),
            keyboardInset: keyboardInset,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();

        final composerSurface = tester.getRect(
          find.byKey(const ValueKey('acp-composer-surface')),
        );
        final activityRect = tester.getRect(find.byType(AcpOngoingActivityBar));
        expect(size.height - composerSurface.bottom, closeTo(16, 0.5));
        expect(composerSurface.left, closeTo(12, 0.5));
        final newest = find
            .textContaining('Floating transcript entry 29', findRichText: true)
            .last;
        expect(
          tester.getRect(newest).bottom,
          lessThanOrEqualTo(activityRect.top),
        );

        // Focusing the composer and opening the keyboard drives padding.bottom
        // from 34 -> 0; the composer must stay mounted, focused, and sit 8 pt
        // above the keyboard.
        await _openComposer(tester);
        await tester.enterText(find.byType(TextField), 'Keep focus');
        await tester.pump();
        keyboardInset.value = 300;
        await tester.pumpAndSettle();

        final field = tester.widget<TextField>(find.byType(TextField));
        expect(field.focusNode?.hasFocus, isTrue);
        expect(find.text('Keep focus'), findsOneWidget);
        final liftedSurface = tester.getRect(
          find.byKey(const ValueKey('acp-composer-surface')),
        );
        expect(
          size.height - 300 - liftedSurface.bottom,
          closeTo(FluttyTheme.spacingSm, 0.5),
        );
      },
    );
  });

  testWidgets(
    'tapping Reconnect while reconnecting triggers an immediate retry with '
    'resetAttempts',
    (tester) async {
      final session = fakeAcpSession(status: AcpConnectionStatus.reconnecting);
      final manager = FakeAcpSessionManager(sessions: [session]);
      await tester.pumpWidget(_wrap(manager));
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Chat actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reconnect'));
      await tester.pumpAndSettle();

      expect(manager.retryReconnectCalls, [
        (key: session.key.value, resetAttempts: false),
        (key: session.key.value, resetAttempts: true),
      ]);
    },
  );

  testWidgets(
    'forced Reconnect on a new session without an id does not detach it',
    (tester) async {
      final session = fakeAcpSession(
        key: fakeAcpKey(acpSessionId: ''),
        status: AcpConnectionStatus.reconnecting,
      );
      final manager = FakeAcpSessionManager(sessions: [session])
        ..retryReconnectResult = false;
      await tester.pumpWidget(_wrap(manager, routeKey: session.key));
      await tester.pumpAndSettle();

      await tester.tap(findTooltip('Chat actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reconnect'));
      await tester.pumpAndSettle();

      expect(manager.detached, isEmpty);
      expect(manager.retryReconnectCalls.last.resetAttempts, isTrue);
    },
  );

  testWidgets(
    'suppresses ongoing activity bar flicker for quick tool calls while '
    'surfacing sustained tools and immediate background work',
    (tester) async {
      final key = fakeAcpKey();
      final streamingSession = fakeAcpSession(
        key: key,
        promptStatus: AcpPromptStatus.streaming,
      );
      final manager = FakeAcpSessionManager(sessions: [streamingSession]);
      addTearDown(manager.dispose);

      Future<void> emitAndPump(AcpSessionManagerState next) async {
        manager.emit(next);
        await tester.pump();
        await tester.pump();
      }

      await tester.pumpWidget(
        _wrap(
          manager,
          size: const Size(427, 800),
          embedded: true,
          connectOnMount: false,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(AcpOngoingActivityBar), findsNothing);

      // A quick 100ms foreground tool never pops AcpOngoingActivityBar into
      // the bottom dock.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              liveTools: {
                'edit-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'pending',
                  title: 'Edit turns.mjs',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(AcpOngoingActivityBar), findsNothing);

      await emitAndPump(AcpSessionManagerState(sessions: [streamingSession]));
      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      expect(find.byType(AcpOngoingActivityBar), findsNothing);

      // A sustained foreground tool surfaces after the dwell window, stays
      // steady across a 100ms gap while the turn is still streaming, and
      // clears immediately once the turn goes idle.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              liveTools: {
                'test-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'pending',
                  title: 'Run tests',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(AcpOngoingActivityBar), findsNothing);

      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(AcpOngoingActivityBar), findsOneWidget);
      expect(find.text('1 queued'), findsOneWidget);

      // Brief idle gap during a streaming turn keeps the bar steady.
      await emitAndPump(AcpSessionManagerState(sessions: [streamingSession]));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(AcpOngoingActivityBar), findsOneWidget);

      // Next tool arrives during the grace window: updates in-place.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              liveTools: {
                'test-2': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'in_progress',
                  title: 'Run lint',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      expect(find.byType(AcpOngoingActivityBar), findsOneWidget);
      expect(find.text('1 running'), findsOneWidget);

      // Once the turn becomes idle with no active tools, the bar hides
      // without waiting for the streaming grace timer.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              promptStatus: AcpPromptStatus.idle,
              liveTools: const {},
            ),
          ],
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(AcpOngoingActivityBar), findsNothing);

      // Non-ephemeral work (such as a scheduled wakeup) surfaces immediately
      // without waiting for the foreground tool dwell delay.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              promptStatus: AcpPromptStatus.idle,
              backgroundWork: AcpBackgroundWork(
                watches: {
                  'sched-1': AcpLiveBackgroundWatch(
                    sessionId: key.acpSessionId,
                    taskId: 'sched-1',
                    startedAt: DateTime(2026),
                    kind: AcpBackgroundWatchKind.schedule,
                    description: 'Check deploy status',
                  ),
                },
              ),
            ),
          ],
        ),
      );
      expect(find.byType(AcpOngoingActivityBar), findsOneWidget);
      expect(find.text('Scheduled: Check deploy status'), findsOneWidget);
    },
  );

  testWidgets(
    'suppresses hosted bottom-bar activity chip flicker for quick tool calls',
    (tester) async {
      final key = fakeAcpKey();
      final actions = AcpChatActionsController();
      addTearDown(actions.dispose);
      final streamingSession = fakeAcpSession(
        key: key,
        promptStatus: AcpPromptStatus.streaming,
      );
      final manager = FakeAcpSessionManager(sessions: [streamingSession]);
      addTearDown(manager.dispose);

      Future<void> emitAndPump(AcpSessionManagerState next) async {
        manager.emit(next);
        await tester.pump();
        await tester.pump();
      }

      await tester.pumpWidget(
        _wrap(
          manager,
          size: const Size(427, 800),
          embedded: true,
          connectOnMount: false,
          chatActions: actions,
          hostsActivityInBottomBar: true,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(actions.activityChip.value, isNull);

      // Quick 100ms tool call never flashes the hosted chip.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              liveTools: {
                'edit-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'pending',
                  title: 'Edit turns.mjs',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(actions.activityChip.value, isNull);

      await emitAndPump(AcpSessionManagerState(sessions: [streamingSession]));
      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      expect(actions.activityChip.value, isNull);

      // Sustained tool call surfaces the chip after the dwell window.
      await emitAndPump(
        AcpSessionManagerState(
          sessions: [
            streamingSession.copyWith(
              liveTools: {
                'test-1': AcpLiveTool(
                  sessionId: key.acpSessionId,
                  status: 'in_progress',
                  title: 'Run tests',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      await tester.pump();
      expect(actions.activityChip.value?.label, '1 running');
    },
  );

  testWidgets(
    'recomputes ongoing activity dwell when the active foreground tool is '
    'replaced without an empty frame',
    (tester) async {
      var clock = DateTime(2026, 12, 4, 19);
      final tool1Start = clock;
      final visibleSnapshots = <bool>[];
      AcpOngoingItem toolItem(String id, String title) => AcpOngoingItem(
        AcpActivityKind.tool,
        AcpActivityPhase.running,
        title,
        'Tool · Running',
        AcpActivityDetailsTarget(title, 'Tool · Running'),
      );

      Widget buildGate(List<AcpOngoingItem> items, DateTime? startedAt) =>
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: AcpDebouncedOngoingActivity(
                items: items,
                agents: const [],
                turnActive: true,
                earliestToolStartedAt: startedAt,
                now: () => clock,
                builder: (context, items, agents, visible) {
                  visibleSnapshots.add(visible);
                  return Text(visible ? 'visible' : 'hidden');
                },
              ),
            ),
          );

      await tester.pumpWidget(buildGate(const [], null));
      await tester.pump();
      expect(find.text('hidden'), findsOneWidget);

      // First tool runs for 300ms (below the 400ms dwell).
      await tester.pumpWidget(
        buildGate([toolItem('t1', 'Edit a')], tool1Start),
      );
      clock = clock.add(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('hidden'), findsOneWidget);

      // Replaced directly by a second tool without an empty intermediate frame:
      // dwell resets to the new start time, so 110ms later it stays hidden.
      final tool2Start = clock;
      await tester.pumpWidget(
        buildGate([toolItem('t2', 'Edit b')], tool2Start),
      );
      clock = clock.add(const Duration(milliseconds: 110));
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.text('hidden'), findsOneWidget);

      // Second tool completes: never flashed visible.
      await tester.pumpWidget(buildGate(const [], null));
      clock = clock.add(kAcpOngoingToolActivityAppearDelay);
      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      expect(visibleSnapshots, everyElement(isFalse));

      // Terminal-only replacement (earliestToolStartedAt == null) also resets
      // the dwell timer when the running terminal identity changes.
      AcpOngoingItem terminalItem(String terminalId, String command) =>
          AcpOngoingItem(
            AcpActivityKind.terminal,
            AcpActivityPhase.running,
            command,
            'Terminal · Running',
            AcpActivityTerminalTarget((
              sessionId: 'sess-1',
              terminalId: terminalId,
              command: command,
            )),
            titleIsCommand: true,
          );

      await tester.pumpWidget(
        buildGate([terminalItem('term-1', 'git status')], null),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('hidden'), findsOneWidget);

      await tester.pumpWidget(
        buildGate([terminalItem('term-2', 'git diff')], null),
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(find.text('hidden'), findsOneWidget);

      await tester.pumpWidget(buildGate(const [], null));
      await tester.pump(kAcpOngoingToolActivityAppearDelay);
      expect(visibleSnapshots, everyElement(isFalse));
    },
  );

  testWidgets(
    'retained subagent propagates live tool startedAt and dwells before '
    'showing its live ticker',
    (tester) async {
      final key = fakeAcpKey();
      final fixedStart = DateTime(2026, 12, 4, 19);
      final baseSession = fakeAcpSession(key: key).copyWith(
        childStates: {
          'scout': (
            status: 'running',
            title: 'Reconnect review',
            description: null,
            canCancel: false,
            stopping: false,
          ),
        },
      );
      final mapped = acpSessionSubagents(
        baseSession.copyWith(
          liveTools: {
            acpScopedToolId('scout', 'quick-read'): AcpLiveTool(
              sessionId: 'scout',
              status: 'in_progress',
              title: 'Quick read',
              startedAt: fixedStart,
            ),
          },
        ),
        const [],
      );
      expect(mapped.single.toolActivity?.call.startedAt, fixedStart);

      final manager = FakeAcpSessionManager(sessions: [baseSession]);
      addTearDown(manager.dispose);

      await tester.pumpWidget(
        _wrap(
          manager,
          size: const Size(427, 800),
          embedded: true,
          connectOnMount: false,
        ),
      );
      await tester.pump();
      await tester.pump();

      // Open the ongoing activity disclosure while the retained subagent is
      // idle on tools, then start a fresh live tool and verify its nested row
      // dwells before appearing.
      final panel = find.byType(AcpOngoingActivityBar);
      await tester.tap(find.text('1 subagent · 1 running'));
      await tester.pump();
      expect(find.byType(AcpSubagentRow), findsOneWidget);
      expect(
        find.descendant(of: panel, matching: find.text('Quick read')),
        findsNothing,
      );

      manager.emit(
        AcpSessionManagerState(
          sessions: [
            baseSession.copyWith(
              liveTools: {
                acpScopedToolId('scout', 'quick-read'): AcpLiveTool(
                  sessionId: 'scout',
                  status: 'in_progress',
                  title: 'Quick read',
                  startedAt: DateTime.now(),
                ),
              },
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.descendant(of: panel, matching: find.text('Quick read')),
        findsNothing,
      );

      // Once the dwell elapses, the nested subtask row appears beneath its
      // subagent without duplicating an inline ticker.
      await tester.pump(kAcpLiveToolTickerAppearDelay);
      await tester.pump(const Duration(milliseconds: 160));
      expect(
        find.descendant(of: panel, matching: find.text('Quick read')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: panel, matching: find.byType(AcpLiveToolTicker)),
        findsNothing,
      );
    },
  );

  group('session archiving and queued notices', () {
    const archiveCapabilities = AcpAgentCapabilities(
      loadSession: true,
      session: AcpSessionCapabilities(list: true, archive: true),
    );

    testWidgets(
      'Archive session action is gated on session.archive capability',
      (tester) async {
        final key = fakeAcpKey();
        final withoutArchive = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: fakeAcpForkCapabilities()),
          ],
        );
        addTearDown(withoutArchive.dispose);

        await tester.pumpWidget(_wrap(withoutArchive));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        expect(find.text('Archive session'), findsNothing);
      },
    );

    testWidgets(
      'Archive session confirms before calling manager.archiveSession',
      (tester) async {
        final key = fakeAcpKey();
        var leftEmbedded = false;
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: archiveCapabilities),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          _wrap(manager, onExitEmbedded: () => leftEmbedded = true),
        );
        await tester.pumpAndSettle();

        // Cancelling keeps the session.
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Archive session'));
        await tester.pumpAndSettle();
        expect(find.text('Archive session?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(manager.archived, isEmpty);

        // Confirming archives the session.
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Archive session'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Archive session'));
        await tester.pumpAndSettle();
        expect(manager.archived, [key.value]);
        expect(leftEmbedded, isFalse);
      },
    );

    testWidgets(
      'resuming an archived session from the picker passes unarchiveFirst: true',
      (tester) async {
        final key = fakeAcpKey();
        final manager = _ArchiveAwareSessionManager(
          sessions: [
            fakeAcpSession(key: key, capabilities: archiveCapabilities),
          ],
          sessionsByFilter: {
            AcpSessionArchiveFilter.exclude: const [
              AcpSessionInfo(
                sessionId: 'active-1',
                cwd: '/home/dev/project',
                title: 'Active thread',
                archived: false,
              ),
            ],
            AcpSessionArchiveFilter.only: const [
              AcpSessionInfo(
                sessionId: 'archived-1',
                cwd: '/home/dev/project',
                title: 'Archived thread',
                archived: true,
              ),
            ],
          },
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrap(manager));
        await tester.pumpAndSettle();

        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Resume another session'));
        await tester.pumpAndSettle();

        // Starts on Active filter (exclude).
        expect(manager.storedSessionArchiveFilters, [
          AcpSessionArchiveFilter.exclude,
        ]);
        expect(find.text('Active thread'), findsOneWidget);
        expect(find.text('Archived thread'), findsNothing);

        // Switch to Archived filter and pick the archived session.
        await tester.tap(find.text('Archived'));
        await tester.pumpAndSettle();
        expect(manager.storedSessionArchiveFilters, [
          AcpSessionArchiveFilter.exclude,
          AcpSessionArchiveFilter.only,
        ]);
        expect(find.text('Archived thread'), findsOneWidget);

        await tester.tap(find.text('Archived thread'));
        await tester.pumpAndSettle();

        expect(manager.resumesInPlace.single.acpSessionId, 'archived-1');
        expect(manager.resumeInPlaceUnarchiveFlags, [true]);
      },
    );

    testWidgets(
      'queued notices show +N more pill and advance cleanly when dismissed',
      (tester) async {
        final key = fakeAcpKey();
        const first = AcpNoticeUpdate(
          title: 'First notice',
          description: 'First detail',
          severity: 'warning',
        );
        const second = AcpNoticeUpdate(title: 'Second notice');
        const third = AcpNoticeUpdate(title: 'Third notice', severity: 'error');
        final manager = _NoticeQueueSessionManager(
          sessions: [
            fakeAcpSession(key: key)
                .copyWith(notices: const [first, second, third]),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrap(manager));
        await tester.pumpAndSettle();

        expect(find.text('First notice'), findsOneWidget);
        expect(find.text('+2 more'), findsOneWidget);
        expect(find.text('Second notice'), findsNothing);

        await tester.tap(findTooltip('Dismiss notice'));
        await tester.pumpAndSettle();

        expect(find.text('First notice'), findsNothing);
        expect(find.text('Second notice'), findsOneWidget);
        expect(find.text('+1 more'), findsOneWidget);

        await tester.tap(findTooltip('Dismiss notice'));
        await tester.pumpAndSettle();

        expect(find.text('Third notice'), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('acp-notice-queue-count')),
          findsNothing,
        );

        await tester.tap(findTooltip('Dismiss notice'));
        await tester.pumpAndSettle();

        expect(find.text('Third notice'), findsNothing);
        expect(findTooltip('Dismiss notice'), findsNothing);
      },
    );

    group('vertical bar scroll controls', () {
      AcpSessionState longSession() => fakeAcpSession(
        timeline: AcpTimeline(
          entries: [
            for (var i = 0; i < 30; i++)
              AcpMessageEntry(
                order: i,
                role: i.isEven ? AcpMessageRole.user : AcpMessageRole.agent,
                messageId: 'duo-scroll-$i',
                content: [AcpTextContent('Conversation message $i ' * 10)],
              ),
          ],
        ),
      );

      testWidgets(
        'places the prompt rail in the vertical bar gutter without overlapping '
        'content',
        (tester) async {
          const outerDisplay = Size(466, 678);
          // Matches outer portrait with Back leading and 4 trailing keys.
          const freeBand = Rect.fromLTRB(396, 226, 440, 436);
          await tester.binding.setSurfaceSize(outerDisplay);
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final manager = FakeAcpSessionManager(sessions: [longSession()]);
          addTearDown(manager.dispose);

          await tester.pumpWidget(
            VerticalBarRailSpaceScope(
              freeBand: freeBand,
              child: _wrap(
                manager,
                size: outerDisplay,
                embedded: true,
                mediaPadding: const EdgeInsets.only(right: 84, bottom: 34),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();

          await tester.drag(
            find.byType(AcpMessageThread),
            const Offset(0, 260),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final threadRect = tester.getRect(find.byType(AcpMessageThread));
          final navRect = tester.getRect(
            find.byKey(const ValueKey('acp-user-prompt-navigation')),
          );

          expect(navRect.left, greaterThanOrEqualTo(threadRect.right));
          expect(navRect.center.dx, closeTo(freeBand.center.dx, 0.01));
          expect(navRect.top, greaterThanOrEqualTo(freeBand.top));
          expect(navRect.bottom, lessThanOrEqualTo(freeBand.bottom));

          // The line scrolls back to the bottom and the rail holds still.
          expect(chatOffersLatest(tester), isTrue);
          await tester.tapAt(latestLine(tester));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(chatOffersLatest(tester), isFalse);
          expect(tester.getRect(promptRail), navRect);
          await tester.pump(const Duration(seconds: 4));
        },
      );

      testWidgets(
        'keeps the prompt rail in a tight vertical bar and moves it into the '
        'margin of a chat whose bar has no room',
        (tester) async {
          const outerLandscape = Size(678, 466);
          const tightBand = Rect.fromLTRB(26, 134, 70, 224);
          await tester.binding.setSurfaceSize(outerLandscape);
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final manager = FakeAcpSessionManager(sessions: [longSession()]);
          addTearDown(manager.dispose);

          Future<void> pumpChat(Rect freeBand) => tester.pumpWidget(
            VerticalBarRailSpaceScope(
              freeBand: freeBand,
              child: _wrap(
                manager,
                size: outerLandscape,
                embedded: true,
                mediaPadding: const EdgeInsets.only(left: 84, bottom: 21),
              ),
            ),
          );
          await pumpChat(tightBand);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();

          await tester.drag(
            find.byType(AcpMessageThread),
            const Offset(0, 260),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final threadRect = tester.getRect(find.byType(AcpMessageThread));
          final navRect = tester.getRect(
            find.byKey(const ValueKey('acp-user-prompt-navigation')),
          );

          expect(navRect.center.dx, closeTo(tightBand.center.dx, 0.01));
          expect(navRect.right, lessThanOrEqualTo(threadRect.left));
          expect(navRect.height, lessThanOrEqualTo(tightBand.height));

          await pumpChat(const Rect.fromLTRB(26, 134, 70, 194));
          final inMargin = tester.getRect(promptRail);
          expect(inMargin.right, lessThanOrEqualTo(threadRect.right));
          expect(inMargin.left, greaterThan(threadRect.center.dx));
          await tester.pump(const Duration(seconds: 4));
        },
      );

      testWidgets(
        'standalone chat places the prompt rail in its VerticalBarAppBar free '
        'band',
        (tester) async {
          const innerWide = Size(951, 669);
          const innerBar = SystemVerticalBar(
            edge: SystemVerticalBarEdge.right,
            itemColumn: Rect.fromLTRB(881, 124, 925, 635),
          );
          await tester.binding.setSurfaceSize(innerWide);
          addTearDown(() => tester.binding.setSurfaceSize(null));

          final manager = FakeAcpSessionManager(sessions: [longSession()]);
          addTearDown(manager.dispose);

          await tester.pumpWidget(
            SystemVerticalBarScope(
              bar: innerBar,
              child: _wrap(
                manager,
                size: innerWide,
                mediaPadding: const EdgeInsets.only(right: 84, bottom: 34),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump();

          await tester.drag(
            find.byType(AcpMessageThread),
            const Offset(0, 260),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final searchRect = tester.getRect(findTooltip('Search chat'));
          final navRect = tester.getRect(
            find.byKey(const ValueKey('acp-user-prompt-navigation')),
          );

          expect(
            navRect.center.dx,
            closeTo(innerBar.itemColumn.center.dx, 0.01),
          );
          expect(
            navRect.bottom + verticalBarItemGap,
            lessThanOrEqualTo(searchRect.top),
          );
          await tester.pump(const Duration(seconds: 4));
        },
      );
    });
  });

  for (final scenario in _UploadReconnect.values) {
    testWidgets('SFTP opens during Send, ${scenario.name}', (tester) async {
      final state = fakeAcpSession(
        timeline: fakeAcpTimeline('working'),
        capabilities: const AcpAgentCapabilities(
          prompt: AcpPromptCapabilities(embeddedContext: true),
        ),
      );
      final manager = FakeAcpSessionManager(sessions: [state]);
      addTearDown(manager.dispose);
      final ssh = MockSshService();
      final waiting = Completer<SftpClient>();
      final stale = InMemorySftpClient();
      final reopened = InMemorySftpClient();
      // SshSession.sftp can return the client before the host sends VERSION.
      final version = Completer<void>();
      final server = SlowSftpServer(
        DistantSftpClient(reopened),
        bytesPerSecond: 1250000,
      )..outage = version.future;
      addTearDown(() => server.client.close().ignore());
      if (!scenario.waitForVersion) version.complete();
      final other = InMemorySftpClient();
      MockSshSession connection(int id, Future<SftpClient> sftp) {
        final session = MockSshSession();
        when(() => session.connectionId).thenReturn(id);
        when(() => session.hostId).thenReturn(state.key.hostId);
        when(() => session.remoteIsWindows).thenReturn(false);
        when(session.sftp).thenAnswer((_) => sftp);
        return session;
      }

      var current = connection(7, Future.value(stale));
      when(() => ssh.getSessionsForHost(any())).thenAnswer((_) => [current]);
      await tester.pumpWidget(
        _wrap(
          manager,
          sshService: ssh,
          overrides: [
            settingsServiceProvider.overrideWithValue(MemorySettingsService()),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final composer =
          tester.widget<AcpComposer>(find.byType(AcpComposer)).controller
            ..setText('Look at this');
      if (scenario != _UploadReconnect.textOnly) {
        final inline = scenario == _UploadReconnect.inlineAttachment;
        composer.addAttachment(
          AcpAttachmentCandidate.memory(
            name: inline ? 'memo.txt' : 'clip.mp4',
            mimeType: inline ? 'text/plain' : 'video/mp4',
            bytes: Uint8List.fromList([65, 66, 67]),
          ),
        );
      }
      await tester.pumpAndSettle();
      // Replace the initial connection before Send. Its successor still
      // needs an SFTP channel when the user confirms Upload.
      if (scenario.waitForVersion &&
          scenario != _UploadReconnect.totalTimeout) {
        // The app caches this client before the user approves the upload.
        waiting.complete(server.client);
      }
      final reconnect = connection(8, waiting.future);
      current = reconnect;
      await tester.tap(findTooltip('Send'));
      await tester.pumpAndSettle();
      if (scenario == _UploadReconnect.textOnly ||
          scenario == _UploadReconnect.inlineAttachment) {
        expect(manager.sentPrompts, hasLength(1));
        waiting.complete(server.client);
        await tester.pumpAndSettle();
        expect(reopened.files, isEmpty);
        return;
      }
      final dialog = find.byType(AlertDialog);
      await tester.tap(
        find.descendant(
          of: dialog,
          matching: find.text(
            scenario == _UploadReconnect.uploadDeclined ? 'Cancel' : 'Upload',
          ),
        ),
      );
      await tester.pump();
      expect(manager.sentPrompts, isEmpty);
      verify(reconnect.sftp).called(1);
      if (scenario != _UploadReconnect.uploadDeclined) {
        expect(composer.error, isNull);
        expect(composer.isEditable, isFalse);
      }
      switch (scenario) {
        case _UploadReconnect.versionReady:
        case _UploadReconnect.uploadsOnce:
        case _UploadReconnect.openError:
        case _UploadReconnect.textOnly:
        case _UploadReconnect.inlineAttachment:
        case _UploadReconnect.uploadDeclined:
          break;
        case _UploadReconnect.stopBeforeVersion:
        case _UploadReconnect.stopped:
          await tester.tap(findTooltip('Stop active turn'));
          await tester.pump();
          expect(composer.isEditable, isTrue);
          expect(composer.error, isNull);
        case _UploadReconnect.switchedBeforeVersion:
        case _UploadReconnect.otherConnection:
          current = connection(9, Future.value(other));
        case _UploadReconnect.sameIdDifferentSession:
          current = connection(8, Future.value(other));
        case _UploadReconnect.otherChat:
          final key = fakeAcpKey(acpSessionId: 'other');
          composer.rebindSession(key, session: fakeAcpSession(key: key));
        case _UploadReconnect.totalTimeout:
          await tester.pump(const Duration(seconds: 6));
          waiting.complete(server.client);
          await tester.pump();
          await tester.pump(const Duration(seconds: 5));
          expect(composer.isEditable, isTrue);
        case _UploadReconnect.versionTimeout:
        case _UploadReconnect.openTimeout:
          await tester.pump(const Duration(seconds: 11));
          expect(composer.isEditable, isTrue);
      }
      // Even a late success must leave a canceled or superseded send alone.
      if (scenario == _UploadReconnect.openError) {
        waiting.completeError(StateError('SFTP closed'));
      } else if (!waiting.isCompleted) {
        waiting.complete(server.client);
      }
      expect(server.client.isClosed, isFalse);
      if (!version.isCompleted) version.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(stale.files, isEmpty);
      expect(other.files, isEmpty);
      if (scenario == _UploadReconnect.uploadsOnce ||
          scenario == _UploadReconnect.versionReady) {
        expect(reopened.files.values.single, [65, 66, 67]);
        expect(manager.sentPrompts, hasLength(1));
        expect(composer.error, isNull);
      } else {
        expect(reopened.files, isEmpty);
        expect(manager.sentPrompts, isEmpty);
        expect(composer.text, 'Look at this');
        if (scenario != _UploadReconnect.uploadDeclined &&
            scenario != _UploadReconnect.stopBeforeVersion &&
            scenario != _UploadReconnect.stopped) {
          expect(composer.error?.message, 'Remote upload is unavailable.');
        }
      }
    });
  }
}

enum _UploadReconnect {
  uploadsOnce,
  stopped,
  otherConnection,
  sameIdDifferentSession,
  otherChat,
  openTimeout,
  openError,
  textOnly,
  inlineAttachment,
  uploadDeclined,
  versionReady(true),
  versionTimeout(true),
  stopBeforeVersion(true),
  switchedBeforeVersion(true),
  totalTimeout(true);

  const _UploadReconnect([this.waitForVersion = false]);

  final bool waitForVersion;
}

class _ArchiveAwareSessionManager extends FakeAcpSessionManager {
  _ArchiveAwareSessionManager({super.sessions, required this.sessionsByFilter});

  final Map<AcpSessionArchiveFilter, List<AcpSessionInfo>> sessionsByFilter;

  @override
  Future<List<AcpSessionInfo>> listStoredSessions(
    AcpSessionKey key, {
    required int max,
    String? cwd,
    AcpSessionArchiveFilter? archived,
    void Function()? onPageLimitReached,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    storedSessionLists.add((max: max, cwd: cwd));
    storedSessionArchiveFilters.add(archived);
    final keyFilter = archived ?? AcpSessionArchiveFilter.exclude;
    return (sessionsByFilter[keyFilter] ?? const <AcpSessionInfo>[])
        .take(max)
        .toList();
  }
}

class _NoticeQueueSessionManager extends FakeAcpSessionManager {
  _NoticeQueueSessionManager({super.sessions});

  @override
  void dismissNotice(AcpSessionKey key, AcpNoticeUpdate notice) {
    final current = state.byKeyValue(key.value);
    if (current == null) return;
    final remaining = [
      for (final item in current.notices)
        if (!identical(item, notice)) item,
    ];
    emit(
      AcpSessionManagerState(sessions: [current.copyWith(notices: remaining)]),
    );
  }
}
