// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_agent_config_store.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_new_session_sheet.dart';
import 'package:monkeyssh/presentation/widgets/ai_session_picker.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

const _openBadge = ValueKey('acp-session-open-badge');

Widget _chat(FakeAcpSessionManager manager) {
  final ssh = MockSshService();
  final sshSession = MockSshSession();
  when(() => sshSession.connectionId).thenReturn(7);
  when(() => sshSession.remoteIsWindows).thenReturn(false);
  when(() => ssh.getSessionsForHost(any())).thenReturn([sshSession]);
  final launchPreferences = MockHostCliLaunchPreferencesService();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  final key = fakeAcpKey();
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
    ],
    child: MaterialApp(
      home: AgentChatScreen(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        attachmentActionsBuilder: (_, _) =>
            const AcpComposerAttachmentActions(),
        connectOnMount: false,
      ),
    ),
  );
}

Future<void> _openChatMenu(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_vert));
  await tester.pumpAndSettle();
}

class _ConnectedSessions extends ActiveSessionsNotifier {
  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{};

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async => const SshConnectionResult(success: true, connectionId: 1);
}

/// Opens the new-session sheet for host 1 with Claude selected.
Future<void> _openNewSessionSheet(
  WidgetTester tester,
  FakeAcpSessionManager manager, {
  SettingsService? settings,
  bool startInYoloMode = false,
}) async {
  final ssh = MockSshService();
  final presets = MockAgentLaunchPresetService();
  final launchPreferences = MockHostCliLaunchPreferencesService();
  when(() => ssh.allSessions).thenReturn(const <SshSession>[]);
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  when(() => ssh.getSession(any())).thenReturn(null);
  when(presets.getAllPresets).thenAnswer((_) async => {});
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
        activeSessionsProvider.overrideWith(_ConnectedSessions.new),
        sshServiceProvider.overrideWithValue(ssh),
        agentLaunchPresetServiceProvider.overrideWithValue(presets),
        hostCliLaunchPreferencesServiceProvider.overrideWithValue(
          launchPreferences,
        ),
        allHostsProvider.overrideWith(
          (ref) => Stream.value(<Host>[testHost()]),
        ),
        acpProvidersProvider.overrideWith(
          (ref) => Stream.value(<AcpProvider>[...acpBuiltinProviders]),
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () => unawaited(
                showAcpNewSessionSheet(
                  context,
                  initialHostId: 1,
                  initialProviderId: AcpBuiltinProviderIds.claudeAgent,
                  initialWorkingDirectory: '~/src/app',
                ),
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

final _claudeKey = fakeAcpKey(providerId: AcpBuiltinProviderIds.claudeAgent);

final _options = AcpSessionOptions(
  configOptions: [
    for (final json in <Map<String, Object?>>[
      {
        'id': 'model',
        'name': 'Model',
        'category': 'model',
        'type': 'select',
        'currentValue': 'sonnet',
        'options': [
          {'value': 'sonnet', 'name': 'Sonnet'},
          {'value': 'opus', 'name': 'Opus'},
        ],
      },
      {
        'id': 'fast',
        'name': 'Fast mode',
        'type': 'boolean',
        'currentValue': false,
      },
    ])
      AcpSessionConfigOption.fromJson(json),
  ],
);

AcpRecentSessionRef _recent(String acpSessionId, String title) =>
    AcpRecentSessionRef(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.claudeAgent,
      bridgeId: 'bridge-$acpSessionId',
      acpSessionId: acpSessionId,
      title: title,
      cwd: '/home/dev/app',
      createdAt: DateTime(2026, 11),
      lastActivityAt: DateTime(2026, 11, 2),
    );

/// Registers widget tests for session rename, status and pre-session
/// options.
void registerWidgetAcpSessionMetaTests() {
  group('acp session meta', () {
    setUpAll(() => FluttyTheme.debugUseSystemFonts = true);
    tearDownAll(() => FluttyTheme.debugUseSystemFonts = false);

    group('rename', () {
      const titleCapabilities = AcpAgentCapabilities(
        session: AcpSessionCapabilities(title: true),
      );

      testWidgets('is offered only when the agent can set titles', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
        addTearDown(manager.dispose);
        await tester.pumpWidget(_chat(manager));
        await tester.pumpAndSettle();
        await _openChatMenu(tester);
        expect(find.text('Rename session'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        manager.emit(
          AcpSessionManagerState(
            sessions: [fakeAcpSession(capabilities: titleCapabilities)],
          ),
        );
        await tester.pumpAndSettle();
        await _openChatMenu(tester);
        expect(find.text('Rename session'), findsOneWidget);
      });

      testWidgets('asks for a name prefilled with the current title', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              title: 'Fix the parser',
              capabilities: titleCapabilities,
            ),
          ],
        );
        addTearDown(manager.dispose);
        await tester.pumpWidget(_chat(manager));
        await tester.pumpAndSettle();
        await _openChatMenu(tester);
        await tester.tap(find.text('Rename session'));
        await tester.pumpAndSettle();

        final field = find.byKey(const ValueKey('acp-rename-session-field'));
        expect(
          tester.widget<TextField>(field).controller!.text,
          'Fix the parser',
        );
        await tester.enterText(field, '   ');
        await tester.pump();
        final rename = find.widgetWithText(FilledButton, 'Rename');
        expect(tester.widget<FilledButton>(rename).onPressed, isNull);

        await tester.enterText(field, '  Parser fuzzing  ');
        await tester.pump();
        await tester.tap(rename);
        await tester.pumpAndSettle();

        expect(manager.renames, [(fakeAcpKey().value, 'Parser fuzzing')]);
        expect(find.byType(AlertDialog), findsNothing);
      });

      testWidgets('keeping the name sends nothing; a refusal says why', (
        tester,
      ) async {
        final manager =
            FakeAcpSessionManager(
                sessions: [
                  fakeAcpSession(
                    title: 'Fix the parser',
                    capabilities: titleCapabilities,
                  ),
                ],
              )
              ..renameError = const AcpSessionError(
                kind: AcpSessionErrorKind.protocol,
                message: 'The agent rejected the request (-32602): Too long.',
              );
        addTearDown(manager.dispose);
        await tester.pumpWidget(_chat(manager));
        await tester.pumpAndSettle();

        await _openChatMenu(tester);
        await tester.tap(find.text('Rename session'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
        await tester.pumpAndSettle();
        expect(manager.renames, isEmpty);

        await _openChatMenu(tester);
        await tester.tap(find.text('Rename session'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('acp-rename-session-field')),
          'A much longer name',
        );
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();

        expect(manager.renames, hasLength(1));
        expect(
          find.text('The agent rejected the request (-32602): Too long.'),
          findsOneWidget,
        );
      });
    });

    group('open sessions', () {
      testWidgets('/resume marks the sessions the agent holds open', (
        tester,
      ) async {
        final manager =
            FakeAcpSessionManager(
                sessions: [
                  fakeAcpSession(
                    capabilities: const AcpAgentCapabilities(
                      loadSession: true,
                      session: AcpSessionCapabilities(status: true),
                    ),
                  ),
                ],
              )
              ..storedSessions = const [
                AcpSessionInfo(
                  sessionId: 'forked',
                  cwd: '/home/dev/project',
                  title: 'The forked attempt',
                  updatedAt: '2026-11-22T10:00:00Z',
                ),
                AcpSessionInfo(
                  sessionId: 'stored',
                  cwd: '/home/dev/project',
                  title: 'Last week’s refactor',
                  updatedAt: '2026-11-20T10:00:00Z',
                ),
                AcpSessionInfo(
                  sessionId: 'session-1',
                  cwd: '/home/dev/project',
                  title: 'This conversation',
                  updatedAt: '2026-11-23T10:00:00Z',
                ),
              ]
              ..sessionStatuses = {
                'forked': AcpSessionStatus.open,
                'stored': AcpSessionStatus.saved,
              };
        addTearDown(manager.dispose);
        await tester.pumpWidget(_chat(manager));
        await tester.pumpAndSettle();
        await _openChatMenu(tester);
        await tester.tap(find.text('Resume another session'));
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.ancestor(
              of: find.text('The forked attempt'),
              matching: find.byType(InkWell),
            ),
            matching: find.byKey(_openBadge),
          ),
          findsOneWidget,
        );
        expect(find.byKey(_openBadge), findsOneWidget);
        // The current session is not asked about.
        expect(manager.sessionStatusQueries.map((query) => query.$2).toSet(), {
          'forked',
          'stored',
        });
        expect(manager.sessionStatusQueries.map((query) => query.$1).toSet(), {
          fakeAcpKey().bridgeId,
        });
      });

      testWidgets('an agent without session/status is never asked', (
        tester,
      ) async {
        final manager =
            FakeAcpSessionManager(
                sessions: [
                  fakeAcpSession(
                    capabilities: const AcpAgentCapabilities(loadSession: true),
                  ),
                ],
              )
              ..storedSessions = const [
                AcpSessionInfo(
                  sessionId: 'forked',
                  cwd: '/home/dev/project',
                  title: 'The forked attempt',
                ),
              ]
              ..sessionStatuses = {'forked': AcpSessionStatus.open};
        addTearDown(manager.dispose);
        await tester.pumpWidget(_chat(manager));
        await tester.pumpAndSettle();
        await _openChatMenu(tester);
        await tester.tap(find.text('Resume another session'));
        await tester.pumpAndSettle();

        expect(find.text('The forked attempt'), findsOneWidget);
        expect(find.byKey(_openBadge), findsNothing);
        expect(manager.sessionStatusQueries, isEmpty);
      });

      testWidgets('the picker asks only about rows it shows, once each', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(390, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final asked = <String>[];
        final sessions = [
          for (var index = 0; index < 60; index++)
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: 'session-$index',
              summary: 'Session number $index',
              lastActive: DateTime(
                2026,
                11,
                20,
              ).subtract(Duration(hours: index)),
            ),
        ];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AiSessionPickerSheet(
                toolName: 'Claude Code',
                initialMaxSessions: 60,
                loadSessions: (_) => Stream.value(
                  DiscoveredSessionsResult(
                    sessions: sessions,
                    attemptedTools: const ['Claude Code'],
                  ),
                ),
                querySessionStatus: (id) async {
                  asked.add(id);
                  return id == 'session-1' ? AcpSessionStatus.open : null;
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(asked, isNotEmpty);
        expect(asked.length, lessThan(sessions.length ~/ 2));
        expect(asked.toSet(), hasLength(asked.length));
        expect(asked, isNot(contains('session-59')));
        expect(find.byKey(_openBadge), findsOneWidget);

        final shown = asked.length;
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
        await tester.pumpAndSettle();
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
        await tester.pumpAndSettle();
        expect(asked.length, greaterThan(shown));
        expect(asked.toSet(), hasLength(asked.length));
      });

      testWidgets('the new-session sheet marks recent sessions held open', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager()
          ..recents = [
            _recent('held', 'Still running'),
            _recent('ended', 'Closed yesterday'),
          ]
          ..sessionStatuses = {'held': AcpSessionStatus.open};
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager);

        final held = find.ancestor(
          of: find.text('Still running'),
          matching: find.byType(RadioListTile<Object?>),
        );
        expect(
          find.descendant(of: held, matching: find.byKey(_openBadge)),
          findsOneWidget,
        );
        expect(find.byKey(_openBadge), findsOneWidget);
        expect(manager.sessionStatusQueries, [
          ('bridge-held', 'held'),
          ('bridge-ended', 'ended'),
        ]);
      });
    });

    group('settings before the session starts', () {
      testWidgets('name the model when the agent lists another first', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager()
          ..newSessionOptionsResult = AcpSessionOptions(
            configOptions: [
              for (final (id, value) in [('mode', 'Plan'), ('model', 'Opus')])
                AcpSessionConfigOption.fromJson({
                  'id': id,
                  'name': id,
                  'type': 'select',
                  'currentValue': value,
                  'options': [
                    {'value': value, 'name': value},
                  ],
                }),
            ],
          );
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager);

        expect(find.text(' · Opus'), findsOneWidget);
      });

      testWidgets('are picked here and sent with the new session', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager()
          ..newSessionOptionsResult = _options
          ..startNewSessionResult = AcpSessionLaunchStarted(_claudeKey);
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager);

        expect(find.text('Session settings'), findsOneWidget);
        expect(find.text(' · Sonnet'), findsOneWidget);
        expect(manager.newSessionOptionsQueries, [
          (
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            cwd: '~/src/app',
          ),
        ]);

        final toggle = find.byKey(
          const ValueKey('acp-new-session-options-toggle'),
        );
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        final model = find.widgetWithText(ListTile, 'Model');
        await tester.ensureVisible(model);
        await tester.tap(model);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Opus'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Fast mode'));
        await tester.tap(find.text('Fast mode'));
        await tester.pumpAndSettle();
        // Open, the rows show the values; closed, the summary does.
        expect(find.text(' · Opus'), findsNothing);
        expect(find.text('Model'), findsOneWidget);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(find.text(' · Opus'), findsOneWidget);

        final start = find.widgetWithText(FilledButton, 'Start session');
        await tester.ensureVisible(start);
        await tester.tap(start);
        await tester.pumpAndSettle();

        final sent = manager.startWorkspaces.single!.initialConfigOptions;
        expect(sent.entries.map((entry) => (entry.key, entry.value)), [
          ('model', 'opus'),
          ('fast', true),
        ]);
        expect(manager.newSessionOptionsQueries, hasLength(1));
      });

      testWidgets('are read once per agent while the sheet is open', (
        tester,
      ) async {
        final manager = FakeAcpSessionManager()
          ..newSessionOptionsResult = _options;
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager);

        await tester.tap(
          find.byKey(const ValueKey('provider-${AcpBuiltinProviderIds.codex}')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(
            const ValueKey('provider-${AcpBuiltinProviderIds.claudeAgent}'),
          ),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('acp-new-session-cwd-field')),
          '~/src/other',
        );
        await tester.pumpAndSettle();

        expect(
          manager.newSessionOptionsQueries.map((query) => query.providerId),
          [AcpBuiltinProviderIds.claudeAgent, AcpBuiltinProviderIds.codex],
        );
      });

      testWidgets('pre-populates remembered settings and sends explicit '
          'default resets in launch options', (tester) async {
        final settings = MemorySettingsService();
        final store = AcpAgentConfigStore(settings);
        await store.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'effort': 'max'},
        );
        // Default model (Sonnet) only lists Medium/High effort; 'max' belongs
        // to the remembered model (Opus).
        final optionsWithModelDependentEffort = AcpSessionOptions(
          configOptions: [
            ..._options.configOptions,
            const AcpSelectConfigOption(
              id: 'effort',
              name: 'Effort',
              category: 'thought_level',
              currentValue: 'medium',
              options: [
                AcpConfigValue(value: 'medium', name: 'Medium'),
                AcpConfigValue(value: 'high', name: 'High'),
              ],
            ),
          ],
        );
        final manager = FakeAcpSessionManager()
          ..newSessionOptionsResult = optionsWithModelDependentEffort
          ..startNewSessionResult = AcpSessionLaunchStarted(_claudeKey);
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager, settings: settings);

        // Remembered model is shown immediately in the summary.
        expect(find.text(' · Opus'), findsOneWidget);

        final toggle = find.byKey(
          const ValueKey('acp-new-session-options-toggle'),
        );
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();

        // Remembered model-dependent effort ('max') stays visible while Opus
        // is selected.
        expect(find.text('max'), findsOneWidget);

        // Switching model back to the agent default (Sonnet) stops displaying
        // 'max' (which Sonnet does not offer) and emits a reset to 'medium'
        // along with 'model': 'sonnet' in initialConfigOptions.
        final model = find.widgetWithText(ListTile, 'Model');
        await tester.ensureVisible(model);
        await tester.tap(model);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Sonnet'));
        await tester.pumpAndSettle();
        expect(find.text('max'), findsNothing);
        expect(find.text('Medium'), findsOneWidget);

        final start = find.widgetWithText(FilledButton, 'Start session');
        await tester.ensureVisible(start);
        await tester.tap(start);
        await tester.pumpAndSettle();

        final sent = manager.startWorkspaces.single!.initialConfigOptions;
        expect(sent, {'model': 'sonnet', 'effort': 'medium'});
        expect(manager.startWorkspaces.single!.initialConfigModelOptionIds, {
          'model',
        });
        // Sheet does not pre-write storage before AcpSessionManager confirms
        // the launch on session/new.
        final saved = await store.read(1, AcpBuiltinProviderIds.claudeAgent);
        expect(saved.configOptions, {'model': 'opus', 'effort': 'max'});
      });

      testWidgets('does not pre-fill saved permission options when host YOLO '
          'mode is enabled', (tester) async {
        final settings = MemorySettingsService();
        final store = AcpAgentConfigStore(settings);
        await store.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'approval_policy': 'ask'},
        );
        final optionsWithPermission = AcpSessionOptions(
          configOptions: [
            ..._options.configOptions,
            const AcpSelectConfigOption(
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
        );
        final manager = FakeAcpSessionManager()
          ..newSessionOptionsResult = optionsWithPermission
          ..startNewSessionResult = AcpSessionLaunchStarted(_claudeKey);
        addTearDown(manager.dispose);
        await _openNewSessionSheet(
          tester,
          manager,
          settings: settings,
          startInYoloMode: true,
        );

        // Model is pre-filled from saved config.
        expect(find.text(' · Opus'), findsOneWidget);
        final toggle = find.byKey(
          const ValueKey('acp-new-session-options-toggle'),
        );
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        // Permission option keeps host YOLO default rather than saved Ask.
        expect(find.text('YOLO'), findsOneWidget);
        expect(find.text('Ask'), findsNothing);
      });

      testWidgets('nothing shows without a running agent, and a failure says '
          'the agent keeps its own', (tester) async {
        final manager = FakeAcpSessionManager();
        addTearDown(manager.dispose);
        await _openNewSessionSheet(tester, manager);
        expect(manager.newSessionOptionsQueries, hasLength(1));
        expect(find.text('Session settings'), findsNothing);

        manager.newSessionOptionsError = TimeoutException('slow');
        await tester.tap(
          find.byKey(const ValueKey('provider-${AcpBuiltinProviderIds.codex}')),
        );
        await tester.pumpAndSettle();
        expect(manager.newSessionOptionsQueries, hasLength(2));
        expect(
          find.text(
            'Couldn’t read the agent’s settings. It starts with its own.',
          ),
          findsOneWidget,
        );
      });
    });
  });
}
