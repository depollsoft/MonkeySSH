// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_model_provider_override.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/services/acp_concurrency_policy.dart';
import 'package:monkeyssh/domain/services/acp_model_provider_store.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_auth_method_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_model_providers_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_sign_in_terminal.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import '../support/memory_settings_service.dart';

class _MockSshService extends Mock implements SshService {}

class _MockLaunchPreferences extends Mock
    implements HostCliLaunchPreferencesService {}

class _ProvidersManager extends FakeAcpSessionManager {
  _ProvidersManager({super.sessions});

  List<AcpProviderInfo> providers = const <AcpProviderInfo>[];
  List<AcpModelProviderOverride> saved = const <AcpModelProviderOverride>[];
  final List<AcpModelProviderOverride> saves = <AcpModelProviderOverride>[];
  final List<String> forgotten = <String>[];
  AcpModelProviderException? saveError;

  @override
  Future<List<AcpProviderInfo>> listModelProviders(AcpSessionKey key) async =>
      providers;

  @override
  Future<List<AcpModelProviderOverride>> savedModelProviders(
    AcpSessionKey key,
  ) async => saved;

  @override
  Future<void> saveModelProvider(
    AcpSessionKey key,
    AcpModelProviderOverride override,
  ) async {
    final error = saveError;
    if (error != null) throw error;
    saves.add(override);
  }

  @override
  Future<void> forgetModelProvider(AcpSessionKey key, String providerId) async {
    forgotten.add(providerId);
  }
}

List<Override> _overrides(
  AcpSessionManager manager, {
  SshService? sshService,
  List<Override> extraOverrides = const <Override>[],
}) {
  final ssh = sshService ?? _MockSshService();
  if (sshService == null) {
    when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  }
  final launchPreferences = _MockLaunchPreferences();
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  return [
    settingsServiceProvider.overrideWithValue(MemorySettingsService()),
    acpSessionManagerProvider.overrideWithValue(manager),
    sshServiceProvider.overrideWithValue(ssh),
    hostCliLaunchPreferencesServiceProvider.overrideWithValue(
      launchPreferences,
    ),
    hostAgentFeaturesProvider.overrideWith(
      (_, _) => Stream.value(const HostAgentFeatures()),
    ),
    ...extraOverrides,
  ];
}

Future<void> _pumpChat(
  WidgetTester tester,
  AcpSessionManager manager, {
  AcpChatActionsController? chatActions,
  bool embedded = false,
  void Function(AcpSessionKey from, AcpSessionKey to)? onSessionRekeyed,
  SshService? sshService,
  List<Override> extraOverrides = const <Override>[],
}) async {
  final key = fakeAcpKey();
  addTearDown(manager.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: _overrides(
        manager,
        sshService: sshService,
        extraOverrides: extraOverrides,
      ),
      child: MaterialApp(
        home: AgentChatScreen(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          connectOnMount: false,
          embedded: embedded,
          onSessionRekeyed: onSessionRekeyed,
          chatActions: chatActions,
          attachmentActionsBuilder: (_, _) =>
              const AcpComposerAttachmentActions(),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_vert));
  await tester.pumpAndSettle();
}

AcpSessionState _session({
  AcpAuthStatus? authStatus,
  AcpAgentCapabilities capabilities = const AcpAgentCapabilities(),
  List<AcpAuthMethod> authMethods = const <AcpAuthMethod>[],
}) => fakeAcpSession(
  capabilities: capabilities,
  authMethods: authMethods,
).copyWith(authStatus: authStatus);

const _signedIn = AcpAuthStatus(
  state: AcpAuthState.authenticated,
  accounts: [
    AcpAuthAccount(
      label: 'Claude Max',
      email: 'dev@example.com',
      organization: 'Example Inc.',
      active: true,
    ),
    AcpAuthAccount(label: 'Vertex AI'),
  ],
);

const _mainRoute = AcpProviderInfo(
  providerId: 'main',
  supported: ['anthropic', 'bedrock'],
  current: AcpProviderConfig(
    apiType: 'anthropic',
    baseUrl: 'https://api.anthropic.com',
  ),
);

/// Opens the providers sheet from a plain button, recording new-chat offers.
Future<List<int>> _pumpSheet(
  WidgetTester tester,
  _ProvidersManager manager,
) async {
  final newChats = <int>[];
  addTearDown(manager.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: _overrides(manager),
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showAcpModelProvidersSheet(
                context,
                sessionKey: fakeAcpKey(),
                providerLabel: 'Claude Code',
                onStartNewChat: () => newChats.add(1),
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
  return newChats;
}

/// Registers widget tests for the account display, the up-front sign-in
/// prompt, and the model providers sheet.
void registerWidgetAcpAuthProvidersTests() {
  group('acp auth and model providers', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('the chat menu names the account and lists every account', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        FakeAcpSessionManager(sessions: [_session(authStatus: _signedIn)]),
      );
      await _openMenu(tester);

      expect(find.text('Signed in as dev@example.com'), findsOneWidget);
      expect(
        find.text('Claude Max · Example Inc. · +1\u00a0more'),
        findsOneWidget,
      );

      await tester.tap(find.text('Signed in as dev@example.com'));
      await tester.pumpAndSettle();
      expect(find.text('Copilot CLI accounts'), findsOneWidget);
      expect(find.text('dev@example.com'), findsOneWidget);
      expect(find.text('Claude Max · Example Inc.'), findsOneWidget);
      expect(find.text('Vertex AI'), findsOneWidget);
      expect(find.text('In use'), findsOneWidget);
    });

    testWidgets('an account without a name or email is named by its label', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        FakeAcpSessionManager(
          sessions: [
            _session(
              authStatus: const AcpAuthStatus(
                state: AcpAuthState.authenticated,
                accounts: [
                  AcpAuthAccount(
                    label: 'Anthropic API key',
                    description: 'API key helper',
                    active: true,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
      await _openMenu(tester);

      expect(find.text('Signed in with Anthropic API key'), findsOneWidget);
      expect(find.text('API key helper'), findsOneWidget);
    });

    testWidgets('no account shows when sign-in is not needed or unknown', (
      tester,
    ) async {
      for (final state in [AcpAuthState.notRequired, AcpAuthState.unknown]) {
        await _pumpChat(
          tester,
          FakeAcpSessionManager(
            sessions: [
              _session(
                authStatus: AcpAuthStatus(
                  state: state,
                  accounts: _signedIn.accounts,
                ),
              ),
            ],
          ),
        );
        await _openMenu(tester);
        expect(find.textContaining('Signed in'), findsNothing);
        expect(find.text('agent sign-in required'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();
      }
    });

    testWidgets('a signed-out agent offers sign-in before the first prompt', (
      tester,
    ) async {
      const agentLogin = AcpAuthMethod(id: 'agent-login', name: 'Agent login');
      final manager = FakeAcpSessionManager(
        sessions: [
          _session(
            authStatus: const AcpAuthStatus(
              state: AcpAuthState.unauthenticated,
            ),
            authMethods: const [agentLogin],
          ),
        ],
      );
      await _pumpChat(tester, manager);

      expect(find.text('agent sign-in required'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Agent login'));
      await tester.pumpAndSettle();

      expect(manager.authenticatedMethodIds, ['agent-login']);
      expect(find.text('Signed in to Copilot CLI.'), findsOneWidget);
    });

    testWidgets('a signed-in agent shows no sign-in prompt', (tester) async {
      await _pumpChat(
        tester,
        FakeAcpSessionManager(sessions: [_session(authStatus: _signedIn)]),
      );
      expect(find.text('agent sign-in required'), findsNothing);
    });

    testWidgets(
      'banner refresh button re-queries auth status and clears sign-in prompt',
      (tester) async {
        final key = fakeAcpKey();
        final manager = FakeAcpSessionManager(
          sessions: [
            _session(
              capabilities: const AcpAgentCapabilities(
                auth: AcpAuthCapabilities(status: true),
              ),
              authStatus: const AcpAuthStatus(
                state: AcpAuthState.unauthenticated,
              ),
            ),
          ],
        );
        manager.onRefreshAuthStatus = (refreshKey) async {
          expect(refreshKey, key);
          manager.emit(
            AcpSessionManagerState(
              sessions: [
                _session(
                  capabilities: const AcpAgentCapabilities(
                    auth: AcpAuthCapabilities(status: true),
                  ),
                  authStatus: _signedIn,
                ),
              ],
            ),
          );
          return _signedIn;
        };
        await _pumpChat(tester, manager);

        expect(find.text('agent sign-in required'), findsOneWidget);
        await tester.tap(findTooltip('Refresh sign-in status'));
        await tester.pumpAndSettle();

        expect(manager.refreshedAuthKeys, [key.value]);
        expect(find.text('agent sign-in required'), findsNothing);
        expect(find.text('Signed in to Copilot CLI.'), findsOneWidget);
      },
    );

    testWidgets(
      'resuming the app automatically refreshes auth status when sign-in is needed',
      (tester) async {
        final key = fakeAcpKey();
        final manager = FakeAcpSessionManager(
          sessions: [
            _session(
              capabilities: const AcpAgentCapabilities(
                auth: AcpAuthCapabilities(status: true),
              ),
              authStatus: const AcpAuthStatus(
                state: AcpAuthState.unauthenticated,
              ),
            ),
          ],
        );
        manager.onRefreshAuthStatus = (_) async {
          manager.emit(
            AcpSessionManagerState(
              sessions: [
                _session(
                  capabilities: const AcpAgentCapabilities(
                    auth: AcpAuthCapabilities(status: true),
                  ),
                  authStatus: _signedIn,
                ),
              ],
            ),
          );
          return _signedIn;
        };
        await _pumpChat(tester, manager);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();

        expect(manager.refreshedAuthKeys, [key.value]);
        expect(find.text('agent sign-in required'), findsNothing);
      },
    );

    testWidgets(
      'chat menu, accounts sheet, and embedded actions controller expose auth refresh',
      (tester) async {
        final key = fakeAcpKey();
        final actions = AcpChatActionsController();
        addTearDown(actions.dispose);
        final manager = FakeAcpSessionManager(
          sessions: [
            _session(
              capabilities: const AcpAgentCapabilities(
                auth: AcpAuthCapabilities(status: true),
              ),
              authStatus: _signedIn,
            ),
          ],
        )..refreshAuthResult = _signedIn;
        await _pumpChat(tester, manager, chatActions: actions);

        await _openMenu(tester);
        expect(find.text('Refresh sign-in status'), findsOneWidget);
        await tester.tap(find.text('Refresh sign-in status'));
        await tester.pumpAndSettle();
        expect(manager.refreshedAuthKeys, [key.value]);

        // Accounts sheet also exposes a refresh header icon.
        await _openMenu(tester);
        await tester.tap(find.text('Signed in as dev@example.com'));
        await tester.pumpAndSettle();
        await tester.tap(findTooltip('Refresh sign-in status'));
        await tester.pumpAndSettle();
        expect(manager.refreshedAuthKeys, [key.value, key.value]);

        // Close sheet and trigger via embedded actions controller.
        Navigator.of(tester.element(find.text('Copilot CLI accounts'))).pop();
        await tester.pumpAndSettle();
        actions.refreshAuth();
        await tester.pumpAndSettle();
        expect(manager.refreshedAuthKeys, [key.value, key.value, key.value]);
      },
    );

    testWidgets(
      'share revocation cancels authentication before route removal',
      (tester) async {
        VoidCallback? revoke;
        final gate = Completer<void>();
        var cancelled = () => false;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    await showAcpAuthMethodSheet(
                      context,
                      registerShareRoute: (route, {onRevoke}) {
                        revoke = onRevoke;
                        return true;
                      },
                      request: AcpAuthenticationRequest(
                        hostId: 1,
                        providerId: 'builtin:copilot-cli',
                        providerLabel: 'Copilot CLI',
                        methods: const [
                          AcpAuthMethod(id: 'agent-login', name: 'Agent login'),
                        ],
                        authenticate:
                            (_, {cancellation, onBrowserLaunch}) async {
                              cancelled = () => cancellation!.isCancelled;
                              await gate.future;
                              return null;
                            },
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Agent login'));
        await tester.pump();
        expect(cancelled(), isFalse);
        revoke!();
        expect(cancelled(), isTrue);
        gate.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'auth method sheet refreshes sign-in status and closes when authenticated',
      (tester) async {
        AcpAuthMethodSelection? selection;
        var attempts = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    selection = await showAcpAuthMethodSheet(
                      context,
                      request: AcpAuthenticationRequest(
                        hostId: 1,
                        providerId: 'builtin:claude-code',
                        providerLabel: 'Claude Code',
                        methods: const [
                          AcpAuthMethod(
                            id: 'claude-login',
                            name: 'Claude.ai Login',
                            type: AcpAuthMethod.terminalType,
                          ),
                        ],
                        authenticate: (
                          _, {
                          cancellation,
                          onBrowserLaunch,
                        }) async => null,
                        refreshAuthentication: () async {
                          attempts++;
                          if (attempts == 1) {
                            return const AcpSessionError(
                              kind: AcpSessionErrorKind.authenticationRequired,
                              message: 'Claude Code still requires sign-in.',
                            );
                          }
                          return null;
                        },
                      ),
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Refresh sign-in status'));
        await tester.pumpAndSettle();
        expect(
          find.text('Claude Code still requires sign-in.'),
          findsOneWidget,
        );
        expect(selection, isNull);

        await tester.tap(find.text('Refresh sign-in status'));
        await tester.pumpAndSettle();
        expect(
          selection,
          isA<AcpAuthMethodChosen>().having(
            (s) => s.choice,
            'choice',
            isA<AcpAuthenticationCompleted>(),
          ),
        );
      },
    );

    testWidgets(
      'refreshing from chooser without auth.status closes chooser and follows failed replacement key',
      (tester) async {
        final oldKey = fakeAcpKey();
        final replacementKey = fakeAcpKey(bridgeId: 'bridge-2');
        final rekeyed = <(AcpSessionKey, AcpSessionKey)>[];
        final manager = FakeAcpSessionManager(
          sessions: [
            _session(
              authMethods: const [
                AcpAuthMethod(id: 'oauth', name: 'Browser Sign-In'),
              ],
            ).copyWith(
              status: AcpConnectionStatus.authenticationRequired,
              pendingAuthentication: true,
              error: const AcpSessionError(
                kind: AcpSessionErrorKind.authenticationRequired,
                message: 'The agent requires authentication.',
              ),
            ),
          ],
        );
        manager.onRestartAfterSignIn = (key, {requireRestart = false}) async {
          expect(requireRestart, isTrue);
          const failureError = AcpSessionError(
            kind: AcpSessionErrorKind.authenticationRequired,
            message: 'Still signed out on replacement bridge.',
          );
          manager
            ..setupFailures[replacementKey.value] = const AcpSetupFailure(
              error: failureError,
              providerLabel: 'Copilot CLI',
            )
            ..emit(AcpSessionManagerState());
          return AcpSessionLaunchFailed(replacementKey, failureError);
        };

        await _pumpChat(
          tester,
          manager,
          embedded: true,
          onSessionRekeyed: (from, to) => rekeyed.add((from, to)),
        );

        await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
        await tester.pumpAndSettle();
        expect(find.byType(AcpAuthMethodSheet), findsOneWidget);

        await tester.tap(find.text('Refresh sign-in status'));
        await tester.pumpAndSettle();

        expect(find.byType(AcpAuthMethodSheet), findsNothing);
        expect(manager.restartAfterSignInCalls, [
          (key: oldKey.value, requireRestart: true),
        ]);
        expect(rekeyed, [(oldKey, replacementKey)]);
        expect(find.text('couldn’t start Copilot CLI'), findsOneWidget);
        expect(
          find.text('Still signed out on replacement bridge.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'banner refresh without auth.status requires restart and reports blocked result',
      (tester) async {
        final key = fakeAcpKey();
        final siblingKey = fakeAcpKey(acpSessionId: 'session-2');
        final manager =
            FakeAcpSessionManager(
                sessions: [
                  _session().copyWith(
                    status: AcpConnectionStatus.authenticationRequired,
                    pendingAuthentication: true,
                    error: const AcpSessionError(
                      kind: AcpSessionErrorKind.authenticationRequired,
                      message: 'The agent requires authentication.',
                    ),
                  ),
                ],
              )
              ..onRestartAfterSignIn =
                  (restartKey, {requireRestart = false}) async {
                    expect(restartKey, key);
                    expect(requireRestart, isTrue);
                    return AcpSessionLaunchBlocked(
                      AcpConcurrencyRequiresChoice(
                        blockingSessionKeys: [siblingKey.value],
                      ),
                    );
                  };

        await _pumpChat(tester, manager);
        await tester.tap(findTooltip('Refresh sign-in status'));
        await tester.pumpAndSettle();

        expect(manager.restartAfterSignInCalls, [
          (key: key.value, requireRestart: true),
        ]);
        expect(
          find.text(
            'Could not refresh sign-in while another session is active.',
          ),
          findsOneWidget,
        );
        expect(find.text('Refreshed Copilot CLI sign-in.'), findsNothing);
      },
    );

    testWidgets(
      'cancelling provider sign-in terminal does not report signed in on stale cached auth status',
      (tester) async {
        registerFallbackValue(const SSHPtyConfig());
        registerFallbackValue(Uint8List(0));
        final key = fakeAcpKey();
        final ssh = _MockSshService();
        final sshSession = MockSshSession();
        final channel = MockSSHSession();
        final stdout = StreamController<Uint8List>.broadcast();
        final stderr = StreamController<Uint8List>.broadcast();
        final done = Completer<void>();
        addTearDown(() async {
          await stdout.close();
          await stderr.close();
        });
        when(() => ssh.getSessionsForHost(1)).thenReturn([sshSession]);
        when(() => sshSession.connectionId).thenReturn(1);
        when(() => sshSession.remoteIsWindows).thenReturn(false);
        when(() => sshSession.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => channel);
        when(() => channel.stdout).thenAnswer((_) => stdout.stream);
        when(() => channel.stderr).thenAnswer((_) => stderr.stream);
        when(() => channel.done).thenAnswer((_) => done.future);
        when(() => channel.exitCode).thenReturn(null);
        when(() => channel.resizeTerminal(any(), any())).thenReturn(null);
        when(() => channel.write(any())).thenReturn(null);
        when(channel.close).thenAnswer((_) {
          if (!done.isCompleted) done.complete();
        });
        final monkeyMux = MockMonkeyMuxService();

        final manager = FakeAcpSessionManager(
          sessions: [
            _session(
              capabilities: const AcpAgentCapabilities(
                auth: AcpAuthCapabilities(status: true),
              ),
              authStatus: _signedIn,
            ).copyWith(
              status: AcpConnectionStatus.authenticationRequired,
              pendingAuthentication: true,
              error: const AcpSessionError(
                kind: AcpSessionErrorKind.authenticationRequired,
                message: 'The agent requires authentication.',
              ),
            ),
          ],
        )..refreshAuthResult = _signedIn;

        await _pumpChat(
          tester,
          manager,
          sshService: ssh,
          extraOverrides: [
            monkeyMuxServiceProvider.overrideWithValue(monkeyMux),
          ],
        );

        await tester.tap(find.widgetWithText(TextButton, 'Sign in'));
        await tester.pumpAndSettle();
        expect(find.byType(AcpSignInTerminalScreen), findsOneWidget);

        await tester.tap(findTooltip('Cancel sign-in'));
        await tester.pumpAndSettle();

        expect(manager.refreshedAuthKeys, [key.value]);
        expect(find.text('Signed in to Copilot CLI.'), findsNothing);
        expect(find.text('Sign-in didn’t finish.'), findsOneWidget);
      },
    );

    testWidgets('model providers are offered only when advertised', (
      tester,
    ) async {
      await _pumpChat(tester, _ProvidersManager(sessions: [_session()]));
      await _openMenu(tester);
      expect(find.text('Model providers'), findsNothing);
    });

    testWidgets('the chat menu opens the provider list', (tester) async {
      final manager =
          _ProvidersManager(
              sessions: [
                _session(
                  capabilities: const AcpAgentCapabilities(providers: true),
                ),
              ],
            )
            ..providers = const [
              AcpProviderInfo(
                providerId: 'main',
                supported: ['anthropic', 'bedrock'],
                required: true,
                current: AcpProviderConfig(
                  apiType: 'anthropic',
                  baseUrl: 'https://api.anthropic.com',
                ),
              ),
              AcpProviderInfo(providerId: 'openai', supported: ['openai']),
              AcpProviderInfo(providerId: 'local', supported: ['_custom']),
            ]
            ..saved = const [AcpModelProviderOverride.disabled('openai')];
      await _pumpChat(tester, manager);
      await _openMenu(tester);
      await tester.tap(find.text('Model providers'));
      await tester.pumpAndSettle();

      // Human names lead; ids and URLs follow on the muted line.
      expect(find.text('Anthropic'), findsOneWidget);
      expect(find.text('main · https://api.anthropic.com'), findsOneWidget);
      expect(find.text('Supports Anthropic, Amazon Bedrock'), findsOneWidget);
      expect(find.text('Required'), findsOneWidget);
      expect(find.text('OpenAI'), findsOneWidget);
      expect(find.text('openai · Off'), findsOneWidget);
      expect(find.text('Saved'), findsOneWidget);
      // Nothing readable: the id leads, unrepeated.
      expect(find.text('local'), findsOneWidget);
      expect(find.text('Off'), findsOneWidget);
      expect(find.text('Supports _custom'), findsOneWidget);

      await tester.tap(find.text('Anthropic'));
      await tester.pumpAndSettle();
      expect(find.text('Save'), findsOneWidget);
      expect(find.text('Turn off'), findsNothing);
    });

    testWidgets('a provider that can be turned off is turned off', (
      tester,
    ) async {
      final manager = _ProvidersManager()..providers = const [_mainRoute];
      final newChats = await _pumpSheet(tester, manager);
      await tester.tap(find.text('Anthropic'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Turn off'));
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
      expect(manager.saves, [const AcpModelProviderOverride.disabled('main')]);
      expect(
        find.text('Turned off. New chats start without it.'),
        findsOneWidget,
      );

      await tester.tap(find.text('New chat'));
      await tester.pumpAndSettle();
      expect(newChats, [1]);
      expect(find.text('Model providers'), findsNothing);
    });

    testWidgets('editing saves the API type, URL, and masked headers', (
      tester,
    ) async {
      final manager = _ProvidersManager()..providers = const [_mainRoute];
      await _pumpSheet(tester, manager);
      await tester.tap(find.text('Anthropic'));
      await tester.pumpAndSettle();
      final url = find.byKey(const ValueKey('model-provider-base-url'));
      expect(find.text('https://api.anthropic.com'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('model-provider-api-type')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Amazon Bedrock · bedrock').last);
      await tester.pumpAndSettle();

      await tester.enterText(url, 'http://gateway.example.com');
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Use https://. http:// only works for localhost or a private '
          'network address.',
        ),
        findsOneWidget,
      );
      expect(manager.saves, isEmpty);

      await tester.enterText(url, 'https://gateway.example.com/bedrock');
      await tester.tap(find.text('Add header'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(AcpModelProviderEditor),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(1), 'Authorization');
      await tester.enterText(fields.at(2), 'Bearer s3cret');
      await tester.pump();
      expect(tester.widget<TextField>(fields.at(2)).obscureText, isTrue);
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(manager.saves, [
        const AcpModelProviderOverride.route(
          providerId: 'main',
          apiType: 'bedrock',
          baseUrl: 'https://gateway.example.com/bedrock',
          headers: [
            AcpMcpNameValue(name: 'Authorization', value: 'Bearer s3cret'),
          ],
        ),
      ]);
      expect(
        find.text('Saved. New chats use it; this one may keep its provider.'),
        findsOneWidget,
      );
      expect(find.text('New chat'), findsOneWidget);
    });

    testWidgets('a saved setting prefills the editor and can be forgotten', (
      tester,
    ) async {
      final manager = _ProvidersManager()
        ..providers = const [_mainRoute]
        ..saved = const [
          AcpModelProviderOverride.route(
            providerId: 'main',
            apiType: 'anthropic',
            baseUrl: 'https://gateway.example.com',
            headers: [AcpMcpNameValue(name: 'X-Team', value: 'infra')],
          ),
        ];
      await _pumpSheet(tester, manager);
      expect(find.text('Saved'), findsOneWidget);
      await tester.tap(find.text('Anthropic'));
      await tester.pumpAndSettle();

      expect(find.text('https://gateway.example.com'), findsOneWidget);
      expect(find.text('X-Team'), findsOneWidget);
      await tester.ensureVisible(find.text('Forget saved setting'));
      await tester.tap(find.text('Forget saved setting'));
      await tester.pumpAndSettle();
      expect(manager.forgotten, ['main']);
      expect(
        find.text('Forgotten. New chats use the agent’s own setting.'),
        findsOneWidget,
      );
    });

    testWidgets('an agent refusal stays in the editor', (tester) async {
      final manager = _ProvidersManager()
        ..providers = const [_mainRoute]
        ..saveError = const AcpModelProviderException(
          'The agent rejected the request (-32602): Unsupported apiType',
        );
      await _pumpSheet(tester, manager);
      await tester.tap(find.text('Anthropic'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(
        find.text(
          'The agent rejected the request (-32602): Unsupported apiType',
        ),
        findsOneWidget,
      );
      expect(find.text('Save'), findsOneWidget);
    });
  });
}
