// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_elicitation_questions.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_handoff_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/acp_elicitation_draft.dart';
import 'package:monkeyssh/presentation/screens/acp_quick_selectors.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_auth_method_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_connection_support.dart';
import 'package:monkeyssh/presentation/widgets/acp_elicitation_form_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_permission_surface.dart';

import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _MockSshService extends Mock implements SshService {}

class _MockLaunchPreferences extends Mock
    implements HostCliLaunchPreferencesService {}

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

class _HandoffPolicyManager extends FakeAcpSessionManager {
  _HandoffPolicyManager({super.sessions});

  final List<AcpPermissionPolicy> resumePermissionPolicies =
      <AcpPermissionPolicy>[];
  AcpSessionLaunchResult? nextResumeResult;

  @override
  Future<AcpSessionLaunchResult> resumeProviderSession({
    required int hostId,
    required String providerId,
    required String acpSessionId,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    bool unarchiveFirst = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool Function()? stillWanted,
  }) async {
    resumePermissionPolicies.add(
      permissionPolicy ??
          (autoApprovePermissions
              ? AcpPermissionPolicy.yolo
              : AcpPermissionPolicy.ask),
    );
    return nextResumeResult!;
  }
}

Widget _wrapChat(
  FakeAcpSessionManager manager, {
  List<Override> extraOverrides = const <Override>[],
  bool embedded = false,
  ValueChanged<AcpSessionKey>? onSessionChanged,
}) {
  final ssh = _MockSshService();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  final launchPreferences = _MockLaunchPreferences();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final key = fakeAcpKey();
  return ProviderScope(
    key: ValueKey(manager),
    overrides: [
      settingsServiceProvider.overrideWithValue(MemorySettingsService()),
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
      hostRepositoryProvider.overrideWithValue(_StubHostRepository()),
      ...extraOverrides,
    ],
    child: MaterialApp(
      theme: FluttyTheme.dark,
      home: AgentChatScreen(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        embedded: embedded,
        onSessionChanged: onSessionChanged,
        connectOnMount: false,
        attachmentActionsBuilder: (_, _) =>
            const AcpComposerAttachmentActions(),
      ),
    ),
  );
}

AcpFormElicitation _parseForm(
  Map<String, Object?> properties, {
  String message = 'Please answer the questions.',
  List<String> required = const [],
}) => AcpElicitationRequest.parse(
  {
    'sessionId': 's1',
    'mode': 'form',
    'message': message,
    'requestedSchema': {
      'type': 'object',
      'properties': properties,
      'required': required,
    },
  },
  formSupported: true,
  urlSupported: false,
) as AcpFormElicitation;

Map<String, Object?> _oneOf(List<String> values) => {
  'oneOf': [
    for (final value in values) {'const': value, 'title': value},
  ],
};

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  group(
    'Item 1: 3-way permission policy UI & Mistral Vibe thinking effort',
    () {
      test('buildAcpQuickSelectors exposes 3-way AcpPermissionPolicy choices and routes callback', () async {
        final chosenPolicies = <AcpPermissionPolicy>[];
        final selectors = buildAcpQuickSelectors(
          fakeAcpSession().copyWith(
            permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
          ),
          providerId: AcpBuiltinProviderIds.copilotCli,
          setConfigOption: (_, _) async {},
          setModel: (_) async {},
          setMode: (_) async {},
          setPermissionPolicy: (policy) async => chosenPolicies.add(policy),
        );

        expect(selectors.map((s) => s.label), ['Permission']);
        final permission = selectors.single;
        expect(
          permission.currentValue,
          AcpPermissionPolicy.autoAcceptEdits.name,
        );
        expect(permission.choices.map((c) => (c.value, c.label)), [
          ('ask', 'Ask'),
          ('autoAcceptEdits', 'Auto-accept edits'),
          ('yolo', 'YOLO'),
        ]);

        await permission.onSelected('ask');
        await permission.onSelected('autoAcceptEdits');
        await permission.onSelected('yolo');
        expect(chosenPolicies, [
          AcpPermissionPolicy.ask,
          AcpPermissionPolicy.autoAcceptEdits,
          AcpPermissionPolicy.yolo,
        ]);
      });

      test('buildAcpQuickSelectors surfaces Read-only cap even with provider '
          'permission select or toggle', () async {
        final configCalls = <(String, Object)>[];
        const selectOpt = AcpSelectConfigOption(
          id: 'approval_policy',
          name: 'Approval',
          category: 'permissions',
          currentValue: 'ask',
          options: [
            AcpConfigValue(value: 'ask', name: 'Ask'),
            AcpConfigValue(value: 'yolo', name: 'YOLO'),
          ],
        );
        final selectSelectors = buildAcpQuickSelectors(
          fakeAcpSession(configOptions: const [selectOpt])
              .copyWith(permissionPolicy: AcpPermissionPolicy.readOnly),
          providerId: AcpBuiltinProviderIds.claudeAgent,
          setConfigOption: (id, value) async => configCalls.add((id, value)),
          setModel: (_) async {},
          setMode: (_) async {},
        );
        final selectPerm = selectSelectors.singleWhere(
          (s) => s.label == 'Permission',
        );
        expect(
          selectPerm.choices
              .firstWhere((c) => c.value == selectPerm.currentValue)
              .label,
          'Read-only',
        );
        expect(selectPerm.choices.map((c) => c.label), [
          'Read-only',
          'Ask',
          'YOLO',
        ]);
        await selectPerm.onSelected('ask');
        expect(configCalls, [('approval_policy', 'ask')]);

        configCalls.clear();
        const toggleOpt = AcpBooleanConfigOption(
          id: 'yolo',
          name: 'YOLO',
          category: 'permissions',
          currentValue: false,
        );
        final toggleSelectors = buildAcpQuickSelectors(
          fakeAcpSession(configOptions: const [toggleOpt])
              .copyWith(permissionPolicy: AcpPermissionPolicy.readOnly),
          providerId: AcpBuiltinProviderIds.claudeAgent,
          setConfigOption: (id, value) async => configCalls.add((id, value)),
          setModel: (_) async {},
          setMode: (_) async {},
        );
        final togglePerm = toggleSelectors.singleWhere(
          (s) => s.label == 'Permission',
        );
        expect(
          togglePerm.choices
              .firstWhere((c) => c.value == togglePerm.currentValue)
              .label,
          'Read-only',
        );
        expect(togglePerm.choices.map((c) => c.label), [
          'Read-only',
          'Ask',
          'YOLO',
        ]);
        await togglePerm.onSelected('false');
        expect(configCalls, [('yolo', false)]);
      });

      test('buildAcpQuickSelectors marks a choice the agent applies after the '
          'running turn', () {
        const model = AcpSelectConfigOption(
          id: 'model',
          name: 'Model',
          category: 'model',
          currentValue: 'smart',
          options: [
            AcpConfigValue(value: 'fast', name: 'Fast'),
            AcpConfigValue(value: 'smart', name: 'Smart'),
          ],
        );
        List<AcpQuickSelectorData> selectors(Set<String> deferred) =>
            buildAcpQuickSelectors(
              fakeAcpSession(configOptions: const [model])
                  .copyWith(deferredConfigOptionIds: deferred),
              providerId: 'custom:agent',
              setConfigOption: (_, _) async {},
              setModel: (_) async {},
              setMode: (_) async {},
            );

        bool marked(Set<String> deferred) =>
            selectors(deferred)
                .singleWhere((selector) => selector.label == 'Model')
                .appliesNextTurn;
        expect(marked(const {'model'}), isTrue);
        expect(marked(const {}), isFalse);
      });

      test('buildAcpQuickSelectors recognizes Mistral Vibe category thinking as Effort', () async {
        final configSets = <(String, Object)>[];
        final selectors = buildAcpQuickSelectors(
          fakeAcpSession(
            configOptions: const [
              AcpSelectConfigOption(
                id: 'vibe_depth',
                name: 'Depth',
                category: 'thinking',
                currentValue: 'balanced',
                options: [
                  AcpConfigValue(value: 'fast', name: 'Fast'),
                  AcpConfigValue(value: 'balanced', name: 'Balanced'),
                  AcpConfigValue(value: 'deep', name: 'Deep'),
                ],
              ),
              AcpSelectConfigOption(
                id: 'thought_lvl',
                name: 'Secondary',
                category: 'thought_level',
                currentValue: 'low',
                options: [
                  AcpConfigValue(value: 'low', name: 'Low'),
                  AcpConfigValue(value: 'high', name: 'High'),
                ],
              ),
            ],
          ),
          providerId: 'custom:mistral-vibe',
          setConfigOption: (id, value) async => configSets.add((id, value)),
          setModel: (_) async {},
          setMode: (_) async {},
          setPermissionPolicy: (_) async {},
        );

        expect(selectors.first.label, 'Effort');
        expect(selectors.first.currentValue, 'balanced');
        expect(selectors.first.choices.map((c) => c.label), [
          'Fast',
          'Balanced',
          'Deep',
        ]);
        await selectors.first.onSelected('deep');
        expect(configSets, [('vibe_depth', 'deep')]);
      });

      testWidgets(
        'AgentChatScreen switches between Ask, Auto-accept edits, and YOLO via setPermissionPolicy',
        (tester) async {
          final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
          addTearDown(manager.dispose);
          await tester.pumpWidget(_wrapChat(manager));
          await tester.pumpAndSettle();

          expect(find.text('Ask'), findsOneWidget);
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Change permission'));
          await tester.pumpAndSettle();

          expect(find.text('Auto-accept edits'), findsOneWidget);
          expect(find.text('YOLO'), findsOneWidget);

          await tester.tap(find.text('Auto-accept edits').last);
          await tester.pumpAndSettle();
          expect(manager.permissionPolicySets, [
            AcpPermissionPolicy.autoAcceptEdits,
          ]);

          // Emit updated session state in autoAcceptEdits mode.
          manager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession().copyWith(
                  permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Auto-accept edits'), findsOneWidget);

          // Switch to YOLO and verify setPermissionPolicy records yolo.
          await tester.tap(findTooltip('Change permission'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('YOLO').last);
          await tester.pumpAndSettle();
          expect(manager.permissionPolicySets, [
            AcpPermissionPolicy.autoAcceptEdits,
            AcpPermissionPolicy.yolo,
          ]);
        },
      );

      testWidgets(
        'AgentChatScreen preserves autoAcceptEdits when handing off to another agent (empty and non-empty)',
        (tester) async {
          const handoffAgents = <AcpHandoffAgent>[
            AcpHandoffAgent(
              id: 'copilot',
              label: 'Copilot CLI',
              providerId: AcpBuiltinProviderIds.copilotCli,
              command: 'copilot --acp',
            ),
            AcpHandoffAgent(
              id: 'codex',
              label: 'Codex',
              providerId: AcpBuiltinProviderIds.codex,
              command: 'codex-acp',
            ),
          ];
          const modelOptions = <AcpSelectConfigOption>[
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
          ];
          final takenKey = fakeAcpKey(
            providerId: AcpBuiltinProviderIds.codex,
            bridgeId: 'bridge-2',
            acpSessionId: 'codex-session-1',
          );

          // 1. Empty conversation -> calls handOffSession with autoAcceptEdits.
          final emptyManager = _HandoffPolicyManager(
            sessions: [
              fakeAcpSession(
                capabilities: const AcpAgentCapabilities(loadSession: true),
                configOptions: modelOptions,
              ).copyWith(permissionPolicy: AcpPermissionPolicy.autoAcceptEdits),
            ],
          )..handOffResults.add(AcpSessionLaunchStarted(takenKey));
          addTearDown(emptyManager.dispose);

          await tester.pumpWidget(
            _wrapChat(
              emptyManager,
              embedded: true,
              onSessionChanged: (_) {},
              extraOverrides: [
                acpHandoffServiceProvider.overrideWithValue(
                  AcpHandoffService(
                    manager: emptyManager,
                    agents: const _FixedHandoffAgents(handoffAgents),
                    isEnabledForHost: (_) => true,
                  ),
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Change model'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Codex'));
          await tester.pumpAndSettle();

          expect(emptyManager.handOffPermissionPolicies, [
            AcpPermissionPolicy.autoAcceptEdits,
          ]);

          // 2. Non-empty conversation -> calls handOffSession directly with
          // autoAcceptEdits and carried handoff context.
          final activeManager = _HandoffPolicyManager(
            sessions: [
              fakeAcpSession(
                capabilities: const AcpAgentCapabilities(loadSession: true),
                timeline: fakeAcpTimeline('Existing message'),
                configOptions: modelOptions,
              ).copyWith(permissionPolicy: AcpPermissionPolicy.autoAcceptEdits),
            ],
          )..handOffResults.add(AcpSessionLaunchStarted(takenKey));
          addTearDown(activeManager.dispose);

          await tester.pumpWidget(
            _wrapChat(
              activeManager,
              embedded: true,
              onSessionChanged: (_) {},
              extraOverrides: [
                acpHandoffServiceProvider.overrideWithValue(
                  AcpHandoffService(
                    manager: activeManager,
                    agents: const _FixedHandoffAgents(handoffAgents),
                    isEnabledForHost: (_) => false,
                  ),
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Change model'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Codex'));
          await tester.pumpAndSettle();

          expect(activeManager.handOffPermissionPolicies, [
            AcpPermissionPolicy.autoAcceptEdits,
          ]);
          expect(
            activeManager.handOffPendingContexts.single?.note,
            contains('Existing message'),
          );

          // 3. Parent with provider-side YOLO permission option (while local
          // permissionPolicy is ask) hands off with AcpPermissionPolicy.yolo.
          final providerYoloManager = _HandoffPolicyManager(
            sessions: [
              fakeAcpSession(
                capabilities: const AcpAgentCapabilities(loadSession: true),
                configOptions: const [
                  ...modelOptions,
                  AcpSelectConfigOption(
                    id: 'approval_policy',
                    name: 'Approval',
                    category: 'permissions',
                    currentValue: 'yolo',
                    options: [
                      AcpConfigValue(value: 'ask', name: 'Ask'),
                      AcpConfigValue(value: 'yolo', name: 'YOLO'),
                    ],
                  ),
                ],
              ).copyWith(permissionPolicy: AcpPermissionPolicy.ask),
            ],
          )..handOffResults.add(AcpSessionLaunchStarted(takenKey));
          addTearDown(providerYoloManager.dispose);

          await tester.pumpWidget(
            _wrapChat(
              providerYoloManager,
              embedded: true,
              onSessionChanged: (_) {},
              extraOverrides: [
                acpHandoffServiceProvider.overrideWithValue(
                  AcpHandoffService(
                    manager: providerYoloManager,
                    agents: const _FixedHandoffAgents(handoffAgents),
                    isEnabledForHost: (_) => true,
                  ),
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byType(TextField));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip('Change model'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Codex'));
          await tester.pumpAndSettle();

          expect(providerYoloManager.handOffPermissionPolicies, [
            AcpPermissionPolicy.yolo,
          ]);
        },
      );
    },
  );

  group('Item 3a: Antigravity permission surface enhancements', () {
    testWidgets(
      'renders interaction_* pending permission as a clean question card without Allow wrapper',
      (tester) async {
        final selected = <String>[];
        var cancelled = false;
        final pending = AcpPendingPermission(
          requestKey: 'req-interaction',
          sessionId: 'sess-1',
          toolCallId: 'interaction_42',
          title: 'Which deployment target should I use?',
          description: 'Select the environment for this rollout.',
          isInteraction: true,
          options: const [
            AcpPermissionOption(
              id: 'opt-staging',
              name: 'Staging cluster',
              kind: AcpPermissionOptionKind.allowOnce,
            ),
            AcpPermissionOption(
              id: 'opt-prod',
              name: 'Production cluster',
              kind: AcpPermissionOptionKind('custom_choice'),
            ),
            AcpPermissionOption(
              id: 'opt-canary',
              name: 'Canary ring',
              kind: AcpPermissionOptionKind.allowAlways,
            ),
          ],
          requestedAt: DateTime(2026),
        );
        final prompt = acpToolPromptFromSession(
          pending,
          onSelect: (id) async => selected.add(id),
          onCancel: () async => cancelled = true,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(body: AcpPermissionSurface(prompts: [prompt])),
          ),
        );

        expect(
          find.text('Which deployment target should I use?'),
          findsOneWidget,
        );
        expect(find.textContaining('Allow Which deployment'), findsNothing);
        expect(
          find.text('Select the environment for this rollout.'),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.help_outline), findsOneWidget);
        expect(find.byIcon(Icons.shield_outlined), findsNothing);
        // Every option is directly selectable without hiding behind More.
        expect(find.text('Staging cluster'), findsOneWidget);
        expect(find.text('Production cluster'), findsOneWidget);
        expect(find.text('Canary ring'), findsOneWidget);
        expect(find.text('More'), findsNothing);

        await tester.tap(find.text('Production cluster'));
        await tester.pumpAndSettle();
        expect(selected, ['opt-prod']);

        // Dismiss cancels an unanswered interaction prompt.
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: AcpPermissionSurface(
                prompts: [
                  acpToolPromptFromSession(
                    AcpPendingPermission(
                      requestKey: 'req-interaction-2',
                      sessionId: 'sess-1',
                      toolCallId: 'interaction_43',
                      title: 'Pick a branch?',
                      isInteraction: true,
                      options: const [
                        AcpPermissionOption(
                          id: 'opt-main',
                          name: 'main',
                          kind: AcpPermissionOptionKind.allowOnce,
                        ),
                      ],
                      requestedAt: DateTime(2026),
                    ),
                    onSelect: (id) async => selected.add(id),
                    onCancel: () async => cancelled = true,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.tap(find.text('Dismiss'));
        await tester.pumpAndSettle();
        expect(cancelled, isTrue);
      },
    );

    testWidgets(
      'displays agy.security.warning on primary options and overflow menu options',
      (tester) async {
        final pending = AcpPendingPermission(
          requestKey: 'req-warn',
          sessionId: 'sess-1',
          toolCallId: 'tool-warn',
          title: 'Run database script',
          description: 'Executes migration SQL against the configured host.',
          options: const [
            AcpPermissionOption(
              id: 'allow-once',
              name: 'Allow once',
              kind: AcpPermissionOptionKind.allowOnce,
              meta: {
                'agy.security.warning': {
                  'title': 'Destructive command',
                  'message': 'This command may modify production tables.',
                },
              },
            ),
            AcpPermissionOption(
              id: 'reject-once',
              name: 'Reject',
              kind: AcpPermissionOptionKind.rejectOnce,
            ),
            AcpPermissionOption(
              id: 'allow-always',
              name: 'Always allow',
              kind: AcpPermissionOptionKind.allowAlways,
              meta: {
                'agy.security.warning': {
                  'message': 'Future commands in this workspace run unchecked.',
                },
              },
            ),
          ],
          requestedAt: DateTime(2026),
        );
        final prompt = acpToolPromptFromSession(
          pending,
          onSelect: (_) async {},
          onCancel: () async {},
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(body: AcpPermissionSurface(prompts: [prompt])),
          ),
        );

        // v2 description is rendered.
        expect(
          find.text('Executes migration SQL against the configured host.'),
          findsOneWidget,
        );
        // Primary option warning is shown with a warning icon.
        expect(
          find.text('This command may modify production tables.'),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);

        // Overflow option warning is shown inside the More menu.
        await tester.tap(find.text('More'));
        await tester.pumpAndSettle();
        expect(
          find.text('Future commands in this workspace run unchecked.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'promotes up to 2 primary options when provider omits allow_once and reject_once',
      (tester) async {
        final selected = <String>[];
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.dark,
            home: Scaffold(
              body: AcpPermissionSurface(
                prompts: [
                  AcpToolPermissionPrompt(
                    stableKey: 'custom-kinds',
                    title: 'Allow custom tool?',
                    options: const [
                      AcpPermissionOption(
                        id: 'opt-1',
                        name: 'Approve workspace',
                        kind: AcpPermissionOptionKind.allowAlways,
                      ),
                      AcpPermissionOption(
                        id: 'opt-2',
                        name: 'Run sandboxed',
                        kind: AcpPermissionOptionKind('sandbox_once'),
                      ),
                      AcpPermissionOption(
                        id: 'opt-3',
                        name: 'Deny forever',
                        kind: AcpPermissionOptionKind.rejectAlways,
                      ),
                    ],
                    onSelect: (id) async => selected.add(id),
                    onCancel: () async {},
                  ),
                ],
              ),
            ),
          ),
        );

        // First two options are promoted onto the primary row; third sits in More.
        expect(find.text('Approve workspace'), findsOneWidget);
        expect(find.text('Run sandboxed'), findsOneWidget);
        expect(find.text('Deny forever'), findsNothing);
        expect(find.text('More'), findsOneWidget);

        await tester.tap(find.text('More'));
        await tester.pumpAndSettle();
        expect(find.text('Deny forever'), findsOneWidget);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Run sandboxed'));
        await tester.pumpAndSettle();
        expect(selected, ['opt-2']);
      },
    );
  });

  group(
    'Item 3b: Elicitation companion folding & numeric q1..q10 ordering',
    () {
      test('generic optional <id>__other and <id>_other fold into otherOrNote and submit cleanly', () {
        final form = _parseForm({
          'framework': {
            'type': 'string',
            'title': 'Which UI framework?',
            ..._oneOf(['Flutter', 'React']),
          },
          'framework__other': {'type': 'string', 'title': 'Other framework'},
          'database': {
            'type': 'string',
            'title': 'Which database?',
            ..._oneOf(['Postgres', 'SQLite']),
          },
          'database_other': {'type': 'string', 'title': 'Other database'},
        });
        final draft = AcpElicitationDraft(form);
        addTearDown(draft.release);

        expect(draft.questionnaire.layout, AcpElicitationLayout.paged);
        expect(draft.questionnaire.questions, hasLength(2));
        final [framework, database] = draft.questionnaire.questions;
        expect(framework.companion?.name, 'framework__other');
        expect(framework.companionRole, AcpCompanionRole.otherOrNote);
        expect(database.companion?.name, 'database_other');
        expect(database.companionRole, AcpCompanionRole.otherOrNote);

        // Exact choice -> content[id]; free text Other -> content[companionId].
        draft
          ..choose(framework, 'Flutter')
          ..setOther(database, chosen: true);
        draft.controllerFor('database_other').text = 'DuckDB';
        expect(draft.content(), {
          'framework': 'Flutter',
          'database_other': 'DuckDB',
        });
      });

      testWidgets(
        'OpenCode qN_custom folds as Other in form sheet and submits companion key',
        (tester) async {
          final form = _parseForm({
            'q1': {
              'type': 'string',
              'title': 'Preferred package manager?',
              ..._oneOf(['pnpm', 'npm']),
            },
            'q1_custom': {
              'type': 'string',
              'description': 'Type your own answer',
            },
          });
          final draft = AcpElicitationDraft(form);
          addTearDown(draft.release);

          expect(draft.questionnaire.layout, AcpElicitationLayout.single);
          final question = draft.questionnaire.questions.single;
          expect(question.companion?.name, 'q1_custom');
          expect(question.companionRole, AcpCompanionRole.otherOrNote);

          AcpElicitationFormOutcome? submitted;
          await tester.pumpWidget(
            MaterialApp(
              theme: FluttyTheme.dark,
              home: Scaffold(
                body: AcpElicitationFormSheet(
                  agentLabel: 'OpenCode',
                  draft: draft,
                  onSend: (outcome) async {
                    submitted = outcome;
                    return null;
                  },
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('Preferred package manager?'), findsOneWidget);
          expect(find.text('Other'), findsOneWidget);

          await tester.tap(find.text('Other'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField), 'bun');
          await tester.pumpAndSettle();

          await tester.tap(find.text('Send answer'));
          await tester.pumpAndSettle();

          expect(submitted, isA<AcpElicitationFormSubmitted>());
          expect((submitted! as AcpElicitationFormSubmitted).content, {
            'q1_custom': 'bun',
          });
        },
      );

      test('Antigravity multi-select qN_other and q1..q10 sort numerically and fold as otherAnswer', () {
        final properties = <String, Object?>{
          'q10': {
            'type': 'string',
            'title': 'Question 10',
            ..._oneOf(['A', 'B']),
          },
          'q10_other': {'type': 'string', 'title': 'Other'},
          'q2': {
            'type': 'string',
            'title': 'Question 2',
            ..._oneOf(['C', 'D']),
          },
          'q2_other': {'type': 'string', 'title': 'Other'},
          'q1': {
            'type': 'array',
            'title': 'Target platforms?',
            'items': {
              'anyOf': [
                {'const': 'ios', 'title': 'iOS'},
                {'const': 'android', 'title': 'Android'},
              ],
            },
          },
          'q1_other': {'type': 'string', 'title': 'Other'},
        };
        final draft = AcpElicitationDraft(_parseForm(properties));
        addTearDown(draft.release);

        expect(
          draft.questionnaire.questions.map((q) => q.field.name).toList(),
          ['q1', 'q2', 'q10'],
        );
        final q1 = draft.questionnaire.questions.first;
        expect(q1.companion?.name, 'q1_other');
        expect(q1.companionRole, AcpCompanionRole.otherAnswer);

        draft
          ..toggleOption(q1, 'ios')
          ..setOther(q1, chosen: true);
        draft.controllerFor('q1_other').text = 'Linux';

        expect(draft.content(), {
          'q1': ['ios'],
          'q1_other': 'Linux',
        });
        expect(draft.summarize(q1).answer, 'iOS, Linux');
      });
    },
  );

  group('Item 6d: env_var auth method guidance', () {
    testWidgets(
      'displays env_var guidance with copyable vars, Optional badge, validated docs link only, and never calls authenticate',
      (tester) async {
        final clipboardCalls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboardCalls.add(call);
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );

        final authenticatedIds = <String>[];
        final openedLinks = <Uri>[];
        final request = AcpAuthenticationRequest(
          hostId: 1,
          providerId: 'custom:openai',
          providerLabel: 'OpenAI Agent',
          methods: const [
            AcpAuthMethod(
              id: 'openai-env',
              name: 'OpenAI API Key',
              type: AcpAuthMethod.envVarType,
              description: 'Provide your OpenAI key in the remote environment.',
              vars: [
                AcpAuthEnvVar(name: 'OPENAI_API_KEY', label: 'Primary API key'),
                AcpAuthEnvVar(
                  name: 'OPENAI_BASE_URL',
                  label: 'Custom endpoint URL',
                  secret: false,
                  optional: true,
                ),
              ],
              link: 'https://platform.openai.com/api-keys',
            ),
            AcpAuthMethod(
              id: 'unsafe-link-env',
              name: 'Local Key',
              type: AcpAuthMethod.envVarType,
              vars: [AcpAuthEnvVar(name: 'LOCAL_TOKEN')],
              link: 'javascript:alert(1)',
            ),
          ],
          authenticate: (method, {cancellation, onBrowserLaunch}) async {
            authenticatedIds.add(method.id);
            return null;
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: Scaffold(
                body: AcpAuthMethodSheet(
                  request: request,
                  onOpenLink: (uri) async {
                    openedLinks.add(uri);
                    return true;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Environment variable setup'), findsOneWidget);
        expect(find.text('OpenAI API Key'), findsOneWidget);
        expect(
          find.text('Provide your OpenAI key in the remote environment.'),
          findsOneWidget,
        );
        expect(find.text('OPENAI_API_KEY'), findsOneWidget);
        expect(find.text('Primary API key'), findsOneWidget);
        expect(find.text('OPENAI_BASE_URL'), findsOneWidget);
        expect(find.text('Custom endpoint URL'), findsOneWidget);
        expect(find.text('Optional'), findsOneWidget);
        expect(find.text('LOCAL_TOKEN'), findsOneWidget);

        // Only the validated https link gets a docs button; javascript: is suppressed.
        expect(find.text('Open docs (platform.openai.com)'), findsOneWidget);
        expect(find.byIcon(Icons.open_in_new), findsOneWidget);

        await tester.tap(find.text('Open docs (platform.openai.com)'));
        await tester.pump();
        expect(openedLinks, [
          Uri.parse('https://platform.openai.com/api-keys'),
        ]);

        // Tapping copy copies the exact variable name.
        await tester.tap(findTooltip('Copy OPENAI_API_KEY'));
        await tester.pump();
        expect(
          (clipboardCalls.single.arguments as Map)['text'],
          'OPENAI_API_KEY',
        );

        // Tapping the env_var card itself never calls authenticate.
        await tester.tap(find.text('OpenAI API Key'));
        await tester.pump();
        expect(authenticatedIds, isEmpty);
      },
    );

    testWidgets(
      'AgentChatScreen opens env_var auth guidance from sign-in banner when only env_var methods exist',
      (tester) async {
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              authMethods: const [
                AcpAuthMethod(
                  id: 'anthropic-env',
                  name: 'Anthropic API Key',
                  type: AcpAuthMethod.envVarType,
                  vars: [AcpAuthEnvVar(name: 'ANTHROPIC_API_KEY')],
                  link: 'https://console.anthropic.com/settings/keys',
                ),
              ],
            ).copyWith(
              authStatus: const AcpAuthStatus(
                state: AcpAuthState.unauthenticated,
              ),
            ),
          ],
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrapChat(manager));
        await tester.pumpAndSettle();

        expect(find.text('agent sign-in required'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
        await tester.pumpAndSettle();

        expect(find.text('Environment variable setup'), findsOneWidget);
        expect(find.text('Anthropic API Key'), findsOneWidget);
        expect(find.text('ANTHROPIC_API_KEY'), findsOneWidget);
        expect(manager.authenticatedMethodIds, isEmpty);
      },
    );
  });
}
