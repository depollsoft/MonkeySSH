// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_worktree.dart';
import 'package:monkeyssh/domain/models/auto_connect_command.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_offer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/view_models/host_edit_view_model.dart';

import '../../helpers/test_fixtures.dart';

HostEditDraft _draft({
  String label = 'Host',
  String hostname = 'example.com',
  String port = '22',
  String username = 'root',
  HostStartupMode startupMode = HostStartupMode.none,
  AutoConnectCommandMode autoConnectMode = AutoConnectCommandMode.none,
  String autoConnectCommand = '',
  String tmuxSession = '',
  String agentTmuxSession = '',
  String agentTmuxExtraFlags = '',
  String portProxyName = '',
  bool autoForwardPorts = false,
  HostAgentFeatures agentFeatures = const HostAgentFeatures(),
  RemoteMuxBackend selectedAgentMuxBackend = RemoteMuxBackend.monkeyMux,
  int? snippetId,
  String agentWorkingDirectory = '',
  AgentWorktreeLaunchOptions? agentWorktree,
  String agentInitialPrompt = '',
}) => (
  label: label,
  hostname: hostname,
  port: port,
  username: username,
  password: '',
  tags: '',
  autoConnectCommand: autoConnectCommand,
  tmuxSession: tmuxSession,
  tmuxWorkingDirectory: '',
  projectDirectories: null,
  tmuxExtraFlags: '',
  agentWorkingDirectory: agentWorkingDirectory,
  agentTmuxSession: agentTmuxSession,
  agentTmuxExtraFlags: agentTmuxExtraFlags,
  agentArguments: '',
  agentWorktree: agentWorktree,
  agentInitialPrompt: agentInitialPrompt,
  portProxyName: portProxyName,
  selectedAgentMuxBackend: selectedAgentMuxBackend,
  selectedKeyId: null,
  selectedGroupId: null,
  selectedJumpHostId: null,
  skipJumpHostOnSsids: null,
  selectedAutoConnectSnippetId: snippetId,
  selectedLightThemeId: null,
  selectedDarkThemeId: null,
  selectedFontFamily: null,
  selectedStartupMode: startupMode,
  selectedAutoConnectMode: autoConnectMode,
  selectedAgentLaunchTool: AgentLaunchTool.codex,
  isFavorite: false,
  disableTmuxStatusBar: false,
  disableAgentTmuxStatusBar: false,
  startClisInYoloMode: false,
  autoForwardPorts: autoForwardPorts,
  connectOnLaunch: false,
  requirePostQuantum: false,
  notificationPrefs: const HostNotificationPrefs(),
  agentFeatures: agentFeatures,
);

/// Registers tests from host_edit_view_model_test.dart.
void registerPresentationViewModelsHostEditViewModelTests() {
  group('host_edit_view_model', () {
    group('host_edit_view_model', () {
      group('suggestMuxSessionName', () {
        test('slugs the label, falling back to the hostname', () {
          expect(
            suggestMuxSessionName(label: 'Proj Alpha!', hostname: 'h'),
            'proj-alpha',
          );
          expect(
            suggestMuxSessionName(label: '  ', hostname: 'build.example.com'),
            'build',
          );
          expect(suggestMuxSessionName(label: '', hostname: ''), 'main');
        });

        test('never reuses another saved host\'s session on the machine', () {
          expect(
            suggestMuxSessionName(
              label: 'Work',
              hostname: 'h',
              taken: const ['work', 'work-2'],
            ),
            'work-3',
          );
        });

        test('a clash on a long name keeps the suffix within the limit', () {
          final base = suggestMuxSessionName(label: 'x' * 60, hostname: 'h');
          final next = suggestMuxSessionName(
            label: 'x' * 60,
            hostname: 'h',
            taken: [base],
          );
          expect(next.length, lessThanOrEqualTo(32));
          expect(next, endsWith('-2'));
        });

        test('stays short and free of characters tmux rejects', () {
          final name = suggestMuxSessionName(
            label: 'a.b:c ${'x' * 60}',
            hostname: 'h',
          );
          expect(name.length, lessThanOrEqualTo(32));
          expect(name, matches(RegExp(r'^[a-z0-9]+(-[a-z0-9]+)*$')));
        });
      });

      test('hostSessionKindForStartup follows the startup choice', () {
        HostSessionKind kind(
          HostStartupMode mode, {
          RemoteMuxBackend backend = RemoteMuxBackend.monkeyMux,
          String session = '',
        }) => hostSessionKindForStartup(
          mode: mode,
          agentMuxBackend: backend,
          agentSessionName: session,
        );
        expect(kind(HostStartupMode.monkeyMux), HostSessionKind.monkeyMux);
        expect(kind(HostStartupMode.muxAuto), HostSessionKind.monkeyMux);
        expect(kind(HostStartupMode.tmux), HostSessionKind.tmux);
        expect(kind(HostStartupMode.none), HostSessionKind.shell);
        expect(kind(HostStartupMode.snippet), HostSessionKind.shell);
        expect(kind(HostStartupMode.agent), HostSessionKind.shell);
        expect(
          kind(HostStartupMode.agent, session: 'a'),
          HostSessionKind.monkeyMux,
        );
        expect(
          kind(
            HostStartupMode.agent,
            backend: RemoteMuxBackend.tmux,
            session: 'a',
          ),
          HostSessionKind.tmux,
        );
      });

      group('HostEditViewModel', () {
        test('unrelated host saves preserve ignored presets until explicit changes', () async {
          final database = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(database.close);
          final repository = HostRepository(
            database,
            SecretEncryptionService.forTesting(),
          );
          final id = await repository.insert(
            HostsCompanion.insert(
              label: 'Host',
              hostname: 'example.com',
              username: 'root',
            ),
          );
          final settings = SettingsService(database);
          const legacy = {'tool': 'geminiCli', 'workingDirectory': '~/legacy'};
          await settings.setJson(SettingKeys.agentLaunchPresets, {
            '$id': legacy,
          });
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(database),
              hostRepositoryProvider.overrideWithValue(repository),
            ],
          );
          addTearDown(container.dispose);
          final viewModel = container.read(
            hostEditViewModelProvider(id).notifier,
          );
          final loaded = await viewModel.loadHost();
          expect(loaded!.preset, isNull);
          viewModel.markInitialDraft(_draft());
          Future<void> save(HostEditDraft draft) async {
            await viewModel.save(
              HostEditSaveRequest(
                draft: draft,
                hasAutomationAccess: true,
                hasAgentPresetAccess: true,
              ),
            );
          }

          await save(_draft(label: 'Renamed host'));
          expect(
            (await settings.getJson(SettingKeys.agentLaunchPresets))!['$id'],
            legacy,
          );
          await save(
            _draft(
              label: 'Renamed host',
              startupMode: HostStartupMode.customCommand,
              autoConnectMode: AutoConnectCommandMode.custom,
              autoConnectCommand: 'echo ready',
            ),
          );
          expect(
            await settings.getJson(SettingKeys.agentLaunchPresets),
            isNull,
          );
          await settings.setJson(SettingKeys.agentLaunchPresets, {
            '$id': legacy,
          });
          await save(
            _draft(
              label: 'Renamed again',
              startupMode: HostStartupMode.customCommand,
              autoConnectMode: AutoConnectCommandMode.custom,
              autoConnectCommand: 'echo ready',
            ),
          );
          expect(
            (await settings.getJson(SettingKeys.agentLaunchPresets))!['$id'],
            legacy,
          );
          await save(
            _draft(
              label: 'Renamed again',
              startupMode: HostStartupMode.agent,
              autoConnectMode: AutoConnectCommandMode.custom,
              agentTmuxSession: 'codex',
            ),
          );
          expect(
            (await settings.getJson(SettingKeys.agentLaunchPresets))!['$id'],
            containsPair('tool', 'codex'),
          );
        });

        test(
          'a new plain-shell host is offered MonkeyMux on first connect',
          () async {
            final database = AppDatabase.forTesting(NativeDatabase.memory());
            addTearDown(database.close);
            final repository = HostRepository(
              database,
              SecretEncryptionService.forTesting(),
            );
            final container = ProviderContainer(
              overrides: [
                databaseProvider.overrideWithValue(database),
                hostRepositoryProvider.overrideWithValue(repository),
              ],
            );
            addTearDown(container.dispose);
            Future<int> create(HostEditDraft draft) => container
                .read(hostEditViewModelProvider(null).notifier)
                .save(
                  HostEditSaveRequest(
                    draft: draft,
                    hasAutomationAccess: true,
                    hasAgentPresetAccess: true,
                  ),
                );
            final offers = container.read(monkeyMuxOfferServiceProvider);

            final plain = await create(_draft(label: 'Plain'));
            final mux = await create(
              _draft(
                label: 'Mux',
                startupMode: HostStartupMode.monkeyMux,
                tmuxSession: 'mux',
              ),
            );
            expect(await offers.takePending(mux), isFalse);
            expect(await offers.takePending(plain), isTrue);
            // Once.
            expect(await offers.takePending(plain), isFalse);
          },
        );

        test(
          'saves clear, edit, or preserve automation fields by access level',
          () async {
            final database = AppDatabase.forTesting(NativeDatabase.memory());
            addTearDown(database.close);
            final repository = HostRepository(
              database,
              SecretEncryptionService.forTesting(),
            );
            final id = await repository.insert(
              HostsCompanion.insert(
                label: 'Host',
                hostname: 'example.com',
                username: 'root',
                autoConnectCommand: const Value('echo stored'),
                autoConnectRequiresConfirmation: const Value(true),
                tmuxSessionName: const Value('stored-session'),
                tmuxWorkingDirectory: const Value('~/stored'),
                tmuxExtraFlags: const Value('-f ~/.tmux.conf'),
                remoteMuxBackend: const Value('tmux'),
              ),
            );
            final container = ProviderContainer(
              overrides: [
                databaseProvider.overrideWithValue(database),
                hostRepositoryProvider.overrideWithValue(repository),
              ],
            );
            addTearDown(container.dispose);
            final viewModel = container.read(
              hostEditViewModelProvider(id).notifier,
            );
            await viewModel.loadHost();
            viewModel.markInitialDraft(_draft());
            Future<Host> save(
              HostEditDraft draft, {
              required bool hasAutomationAccess,
            }) async {
              await viewModel.save(
                HostEditSaveRequest(
                  draft: draft,
                  hasAutomationAccess: hasAutomationAccess,
                  hasAgentPresetAccess: hasAutomationAccess,
                ),
              );
              return (await repository.getById(id))!;
            }

            // Without automation access, an automation startup mode keeps every
            // stored automation and legacy remote-window field untouched.
            var host = await save(
              _draft(
                startupMode: HostStartupMode.customCommand,
                autoConnectMode: AutoConnectCommandMode.custom,
                autoConnectCommand: 'echo edited',
                tmuxSession: 'edited-session',
              ),
              hasAutomationAccess: false,
            );
            expect(host.autoConnectCommand, 'echo stored');
            expect(host.autoConnectRequiresConfirmation, isTrue);
            expect(host.tmuxSessionName, 'stored-session');
            expect(host.tmuxWorkingDirectory, '~/stored');
            expect(host.tmuxExtraFlags, '-f ~/.tmux.conf');
            expect(host.remoteMuxBackend, 'tmux');

            // With access, a custom command replaces the stored one and the
            // confirmation flag resets because the command changed.
            host = await save(
              _draft(
                startupMode: HostStartupMode.customCommand,
                autoConnectMode: AutoConnectCommandMode.custom,
                autoConnectCommand: '  echo edited  ',
              ),
              hasAutomationAccess: true,
            );
            expect(host.autoConnectCommand, 'echo edited');
            expect(host.autoConnectSnippetId, isNull);
            expect(host.autoConnectRequiresConfirmation, isFalse);
            expect(host.tmuxSessionName, isNull);
            expect(host.tmuxWorkingDirectory, isNull);
            expect(host.tmuxExtraFlags, isNull);
            expect(host.remoteMuxBackend, isNull);

            // Remote-window modes persist the mux fields and drop automation.
            host = await save(
              _draft(startupMode: HostStartupMode.tmux, tmuxSession: 'main'),
              hasAutomationAccess: false,
            );
            expect(host.autoConnectCommand, isNull);
            expect(host.autoConnectRequiresConfirmation, isFalse);
            expect(host.tmuxSessionName, 'main');
            expect(host.remoteMuxBackend, 'tmux');

            // "Do nothing" clears everything regardless of access.
            host = await save(_draft(), hasAutomationAccess: false);
            expect(host.autoConnectCommand, isNull);
            expect(host.tmuxSessionName, isNull);
            expect(host.remoteMuxBackend, isNull);
          },
        );

        test('caches an upgraded snippet as auto-connect sends it', () async {
          final database = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(database.close);
          final repository = HostRepository(
            database,
            SecretEncryptionService.forTesting(),
          );
          final snippetId = await SnippetRepository(database).insert(
            SnippetsCompanion.insert(
              name: 'Index',
              command: r"mongosh --eval 'db.c.find(\{key:1})'",
            ),
          );
          final id = await repository.insert(
            HostsCompanion.insert(
              label: 'Host',
              hostname: 'example.com',
              username: 'root',
            ),
          );
          final container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(database),
              hostRepositoryProvider.overrideWithValue(repository),
            ],
          );
          addTearDown(container.dispose);
          final viewModel = container.read(
            hostEditViewModelProvider(id).notifier,
          );
          await viewModel.loadHost();
          viewModel.markInitialDraft(_draft());

          await viewModel.save(
            HostEditSaveRequest(
              draft: _draft(
                startupMode: HostStartupMode.snippet,
                autoConnectMode: AutoConnectCommandMode.snippet,
                snippetId: snippetId,
              ),
              hasAutomationAccess: true,
              hasAgentPresetAccess: true,
            ),
          );

          final host = (await repository.getById(id))!;
          expect(host.autoConnectSnippetId, snippetId);
          expect(
            host.autoConnectCommand,
            "mongosh --eval 'db.c.find({key:1})'",
          );
        });

        test('reports stable validation targets and messages', () {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final viewModel = container.read(
            hostEditViewModelProvider(null).notifier,
          );

          expect(
            viewModel.validateDraft(_draft(label: '')),
            isA<HostEditValidationIssue>()
                .having(
                  (issue) => issue.target,
                  'target',
                  HostEditValidationTarget.label,
                )
                .having(
                  (issue) => issue.message,
                  'message',
                  'Fix label to save this host',
                ),
          );
          expect(
            viewModel.validateDraft(
              _draft(portProxyName: '-invalid', autoForwardPorts: true),
            ),
            isA<HostEditValidationIssue>()
                .having(
                  (issue) => issue.target,
                  'target',
                  HostEditValidationTarget.portProxyName,
                )
                .having(
                  (issue) => issue.message,
                  'message',
                  'Fix proxy domain to save this host',
                ),
          );
          expect(
            viewModel.validateDraft(_draft(portProxyName: '-invalid')),
            isNull,
          );
          expect(
            viewModel.validateDraft(
              _draft(
                startupMode: HostStartupMode.customCommand,
                autoConnectMode: AutoConnectCommandMode.custom,
              ),
            ),
            isA<HostEditValidationIssue>()
                .having(
                  (issue) => issue.target,
                  'target',
                  HostEditValidationTarget.customCommand,
                )
                .having(
                  (issue) => issue.message,
                  'message',
                  'Fix custom command to save this host',
                ),
          );
          expect(
            viewModel.validateDraft(
              _draft(startupMode: HostStartupMode.monkeyMux),
            ),
            isA<HostEditValidationIssue>()
                .having(
                  (issue) => issue.target,
                  'target',
                  HostEditValidationTarget.tmuxSession,
                )
                .having(
                  (issue) => issue.message,
                  'message',
                  'Fix MonkeyMux workspace name to save this host',
                ),
          );
          expect(
            viewModel.validateDraft(
              _draft(
                startupMode: HostStartupMode.snippet,
                autoConnectMode: AutoConnectCommandMode.snippet,
              ),
            ),
            isA<HostEditValidationIssue>()
                .having(
                  (issue) => issue.target,
                  'target',
                  HostEditValidationTarget.snippet,
                )
                .having(
                  (issue) => issue.message,
                  'message',
                  'Choose a startup snippet to save this host',
                ),
          );
        });

        test('validates worktree settings and saves them on the preset', () {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final viewModel = container.read(
            hostEditViewModelProvider(null).notifier,
          );

          expect(
            viewModel.validateDraft(
              _draft(
                startupMode: HostStartupMode.agent,
                agentWorkingDirectory: '~/src/app',
                agentWorktree: const AgentWorktreeLaunchOptions(),
              ),
            ),
            isA<HostEditValidationIssue>().having(
              (issue) => issue.target,
              'target',
              HostEditValidationTarget.agentSession,
            ),
          );
          expect(
            viewModel.validateDraft(
              _draft(
                startupMode: HostStartupMode.agent,
                agentTmuxSession: 'agents',
                agentWorktree: const AgentWorktreeLaunchOptions(),
              ),
            ),
            isA<HostEditValidationIssue>().having(
              (issue) => issue.target,
              'target',
              HostEditValidationTarget.agentWorktree,
            ),
          );
          final valid = _draft(
            startupMode: HostStartupMode.agent,
            agentTmuxSession: 'agents',
            agentWorkingDirectory: '~/src/app',
            agentWorktree: const AgentWorktreeLaunchOptions(
              branchTemplate: 'wip/{id}',
            ),
            agentInitialPrompt: '  Summarise the open tasks.  ',
          );
          expect(viewModel.validateDraft(valid), isNull);

          final preset = buildCurrentAgentLaunchPreset(valid)!;
          expect(preset.worktree?.branchTemplate, 'wip/{id}');
          expect(preset.initialPrompt, 'Summarise the open tasks.');

          viewModel.markInitialDraft(valid);
          expect(
            viewModel.updateDraft(
              _draft(
                startupMode: HostStartupMode.agent,
                agentTmuxSession: 'agents',
                agentWorkingDirectory: '~/src/app',
                agentInitialPrompt: '  Summarise the open tasks.  ',
              ),
            ),
            isTrue,
          );
        });

        test('tracks dirty state from the initial draft boundary', () {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final viewModel = container.read(
            hostEditViewModelProvider(null).notifier,
          );
          final initialDraft = _draft();

          viewModel.markInitialDraft(initialDraft);

          expect(viewModel.updateDraft(initialDraft), isFalse);
          expect(viewModel.updateDraft(_draft(label: 'Changed')), isTrue);
        });

        test('maps remote window startup modes to mux backends', () {
          expect(
            HostStartupMode.muxAuto.remoteMuxBackend,
            RemoteMuxBackend.auto,
          );
          expect(
            HostStartupMode.monkeyMux.remoteMuxBackend,
            RemoteMuxBackend.monkeyMux,
          );
          expect(HostStartupMode.tmux.remoteMuxBackend, RemoteMuxBackend.tmux);
          expect(HostStartupMode.none.remoteMuxBackend, isNull);
        });
      });

      group('tmux status bar helpers', () {
        test('round trip hidden status bar checkbox flags', () {
          const storedFlags = r'-f ~/.tmux.conf \; set status off';

          expect(hasTmuxDisableStatusBarCommand(storedFlags), isTrue);
          expect(
            stripTmuxDisableStatusBarCommand(storedFlags),
            '-f ~/.tmux.conf',
          );
          expect(
            resolveTmuxExtraFlags(
              extraFlags: '-f ~/.tmux.conf',
              disableStatusBar: true,
            ),
            storedFlags,
          );
        });
      });
      group('host_edit_view_model_lifetime', () {
        final host = testHost(label: 'Host', hostname: 'example.com');
        ProviderContainer containerFor(
          _LoadGate gate, {
          Host? existing,
        }) => ProviderContainer(
          overrides: [
            hostRepositoryProvider.overrideWithValue(_Hosts(gate, existing)),
            portForwardRepositoryProvider.overrideWithValue(_Ports(gate)),
            agentLaunchPresetServiceProvider.overrideWithValue(_Presets(gate)),
            hostCliLaunchPreferencesServiceProvider.overrideWithValue(
              _Preferences(gate),
            ),
          ],
        );

        for (var stage = 0; stage < 4; stage++) {
          test('load stops after disposal during dependency $stage', () async {
            final gate = _LoadGate(stage);
            final container = containerFor(gate, existing: host);
            final provider = hostEditViewModelProvider(host.id);
            final subscription = container.listen(provider, (_, _) {});
            final viewModel = container.read(provider.notifier);
            final loading = viewModel.loadHost();
            await gate.reached.future;

            subscription.close();
            await container.pump();
            gate.release.complete();

            expect(await loading, isNull);
            expect(gate.calls, List.generate(stage + 1, (index) => index));
            container.dispose();
          });
        }

        test(
          'missing host completion after container disposal is ignored',
          () async {
            final gate = _LoadGate(0);
            final container = containerFor(gate);
            final loading = container
                .read(hostEditViewModelProvider(1).notifier)
                .loadHost();
            await gate.reached.future;
            container.dispose();
            gate.release.complete();
            expect(await loading, isNull);
            expect(gate.calls, [0]);
          },
        );

        test('mounted load still publishes all host dependencies', () async {
          final gate = _LoadGate(3);
          final container = containerFor(gate, existing: host);
          addTearDown(container.dispose);
          final provider = hostEditViewModelProvider(host.id);
          final subscription = container.listen(provider, (_, _) {});
          addTearDown(subscription.close);
          final loading = container.read(provider.notifier).loadHost();
          await gate.reached.future;
          expect(container.read(provider).isLoading, isTrue);
          gate.release.complete();

          expect((await loading)!.host, host);
          expect(container.read(provider).existingHost, host);
          expect(container.read(provider).isLoading, isFalse);
          expect(gate.calls, [0, 1, 2, 3]);
        });
      });
    });
  });
}

class _LoadGate {
  _LoadGate(this.blockedStage);

  final int blockedStage;
  final reached = Completer<void>();
  final release = Completer<void>();
  final calls = <int>[];

  Future<T> run<T>(int stage, T value) async {
    calls.add(stage);
    if (stage == blockedStage) {
      reached.complete();
      await release.future;
    }
    return value;
  }
}

class _Hosts extends Fake implements HostRepository {
  _Hosts(this.gate, this.host);
  final _LoadGate gate;
  final Host? host;

  @override
  Future<Host?> getById(int id) => gate.run(0, host);
}

class _Ports extends Fake implements PortForwardRepository {
  _Ports(this.gate);
  final _LoadGate gate;

  @override
  Future<List<PortForward>> getByHostId(int hostId) => gate.run(1, []);
}

class _Presets extends Fake implements AgentLaunchPresetService {
  _Presets(this.gate);
  final _LoadGate gate;

  @override
  Future<AgentLaunchPreset?> getPresetForHost(int hostId) => gate.run(2, null);
}

class _Preferences extends Fake implements HostCliLaunchPreferencesService {
  _Preferences(this.gate);
  final _LoadGate gate;

  @override
  Future<HostCliLaunchPreferences> getPreferencesForHost(int hostId) =>
      gate.run(3, const HostCliLaunchPreferences());
}
