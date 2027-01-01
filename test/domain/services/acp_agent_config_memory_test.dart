import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/commands/duplicate_host_command.dart';
import 'package:monkeyssh/domain/models/acp_agent_config_preferences.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_saved_chat.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_agent_config_store.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_saved_chat_store.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

class _ReplayTransport extends FakeAcpTransport implements AcpDecodedTransport {
  @override
  Stream<AcpDecodedFrame> get incomingFrames => incoming.map((bytes) {
    final message = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    return AcpDecodedFrame(
      message: message,
      byteLength: bytes.length,
      isReplay: message['method'] == 'session/update',
    );
  });
}

const _defaultConfigOptions = <Map<String, Object?>>[
  {
    'id': 'effort',
    'name': 'Effort',
    'category': 'thought_level',
    'type': 'select',
    'currentValue': 'medium',
    'options': [
      {'value': 'low', 'name': 'Low'},
      {'value': 'medium', 'name': 'Medium'},
      {'value': 'high', 'name': 'High'},
    ],
  },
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
  {'id': 'fast', 'name': 'Fast mode', 'type': 'boolean', 'currentValue': false},
];

List<Map<String, Object?>> _applyOptionChange(
  List<Map<String, Object?>> current,
  String configId,
  Object value,
) => [
  for (final option in current)
    if (option['id'] == configId)
      {...option, 'currentValue': value}
    else
      option,
];

class _SavedChat extends AcpSavedChatStore {
  _SavedChat(this.state) : super(SecretEncryptionService.forTesting());

  final AcpSessionState state;

  @override
  Future<AcpReopenedChat?> read(AcpSessionKey key) async => key != state.key
      ? null
      : (
          chat: AcpSavedChat(
            state: state,
            sequence: 0,
            bridgeStartedAt: state.createdAt,
          ),
          timeline: AcpTimelineBuilder(),
          bytes: 0,
        );
}

void main() {
  group('AcpAgentConfigPreferences', () {
    test('round-trips JSON and ignores malformed values', () {
      final prefs = AcpAgentConfigPreferences(
        configOptions: const {'model': 'opus', 'effort': 'high', 'fast': true},
        legacyModelId: 'claude-opus-4-6',
        legacyModeId: 'code',
        permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
      );
      expect(AcpAgentConfigPreferences.fromJson(prefs.toJson()), prefs);

      final parsed = AcpAgentConfigPreferences.fromJson(const <String, Object?>{
        'configOptions': <Object?, Object?>{
          '': 'empty-key',
          'model': 'opus',
          'bad': 42,
          'fast': false,
        },
        'legacyModelId': '',
        'legacyModeId': 123,
        'permissionPolicy': 'not_a_policy',
      });
      expect(parsed.configOptions, {'model': 'opus', 'fast': false});
      expect(parsed.legacyModelId, isNull);
      expect(parsed.legacyModeId, isNull);
      expect(parsed.permissionPolicy, isNull);
      expect(AcpAgentConfigPreferences.fromJson('not-a-map').isEmpty, isTrue);
    });

    test('orders model options first when applying and merging', () {
      final parsed = [
        for (final raw in _defaultConfigOptions)
          AcpSessionConfigOption.fromJson(raw),
      ];
      expect(orderAcpConfigOptionsForApply(parsed).map((o) => o.id).toList(), [
        'model',
        'effort',
        'fast',
      ]);

      final merged = mergeAcpInitialConfigOptions(
        saved: const {'effort': 'high', 'model': 'opus', 'fast': true},
        explicit: const {'effort': 'low'},
      );
      expect(merged.entries.map((e) => (e.key, e.value)).toList(), [
        ('model', 'opus'),
        ('effort', 'low'),
        ('fast', true),
      ]);

      // Non-literal explicit model selector IDs still sort ahead of saved
      // effort.
      final nonLiteralModel = mergeAcpInitialConfigOptions(
        saved: const {'effort': 'max'},
        explicit: const {'selected_model': 'opus'},
        explicitModelOptionIds: const {'selected_model'},
      );
      expect(nonLiteralModel.entries.map((e) => (e.key, e.value)).toList(), [
        ('selected_model', 'opus'),
        ('effort', 'max'),
      ]);

      // Pure explicit picks keep their original order untouched.
      final explicitOnly = mergeAcpInitialConfigOptions(
        saved: const {},
        explicit: const {'effort': 'high', 'model': 'opus'},
      );
      expect(explicitOnly.entries.map((e) => (e.key, e.value)).toList(), [
        ('effort', 'high'),
        ('model', 'opus'),
      ]);
    });
  });

  group('AcpAgentConfigStore and host lifecycle', () {
    late AppDatabase db;
    late SettingsService settings;
    late AcpAgentConfigStore store;
    late HostRepository hostRepository;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(db);
      store = AcpAgentConfigStore(settings);
      hostRepository = HostRepository(db, SecretEncryptionService.forTesting());
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'isolates preferences per host and agent and preserves option order',
      () async {
        await store.saveConfigOption(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          configId: 'effort',
          value: 'high',
          optionOrder: const ['model', 'effort', 'fast'],
        );
        await store.saveConfigOption(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          configId: 'model',
          value: 'opus',
          optionOrder: const ['model', 'effort', 'fast'],
        );
        await store.saveConfigOption(
          1,
          AcpBuiltinProviderIds.codex,
          configId: 'model',
          value: 'gpt-5-codex',
        );
        await store.saveLegacyModel(
          2,
          AcpBuiltinProviderIds.claudeAgent,
          'haiku',
        );
        await store.saveLegacyMode(
          2,
          AcpBuiltinProviderIds.claudeAgent,
          'high',
        );

        final host1Claude = await store.read(
          1,
          AcpBuiltinProviderIds.claudeAgent,
        );
        expect(
          host1Claude.configOptions.entries
              .map((e) => (e.key, e.value))
              .toList(),
          [('model', 'opus'), ('effort', 'high')],
        );
        expect(
          (await store.read(1, AcpBuiltinProviderIds.codex)).configOptions,
          {'model': 'gpt-5-codex'},
        );

        final host2Claude = await store.read(
          2,
          AcpBuiltinProviderIds.claudeAgent,
        );
        expect(host2Claude.configOptions, isEmpty);
        expect(host2Claude.legacyModelId, 'haiku');
        expect(host2Claude.legacyModeId, 'high');
      },
    );

    test(
      'HostRepository.delete removes saved agent config for deleted host only',
      () async {
        final hostA = await hostRepository.insert(
          HostsCompanion.insert(
            label: 'Host A',
            hostname: 'a.example.com',
            username: 'dev',
          ),
        );
        final hostB = await hostRepository.insert(
          HostsCompanion.insert(
            label: 'Host B',
            hostname: 'b.example.com',
            username: 'dev',
          ),
        );

        await store.saveConfigOption(
          hostA,
          AcpBuiltinProviderIds.claudeAgent,
          configId: 'model',
          value: 'opus',
        );
        await store.saveConfigOption(
          hostB,
          AcpBuiltinProviderIds.claudeAgent,
          configId: 'model',
          value: 'sonnet',
        );

        await hostRepository.delete(hostA);

        expect(
          (await store.read(hostA, AcpBuiltinProviderIds.claudeAgent)).isEmpty,
          isTrue,
        );
        expect(
          (await store.read(
            hostB,
            AcpBuiltinProviderIds.claudeAgent,
          )).configOptions,
          {'model': 'sonnet'},
        );
      },
    );

    test('DuplicateHostCommand copies remembered agent config', () async {
      final sourceId = await hostRepository.insert(
        HostsCompanion.insert(
          label: 'Primary',
          hostname: 'primary.example.com',
          username: 'dev',
        ),
      );
      await store.saveConfigOptions(
        sourceId,
        AcpBuiltinProviderIds.claudeAgent,
        const {'model': 'opus', 'effort': 'high'},
      );

      final command = DuplicateHostCommand(
        db: db,
        hostRepository: hostRepository,
        presetService: AgentLaunchPresetService(settings),
        cliPreferencesService: HostCliLaunchPreferencesService(settings),
        agentConfigStore: store,
      );
      final source = (await hostRepository.getById(sourceId))!;
      final duplicateId = await command.execute(source);

      expect(
        (await store.read(
          duplicateId,
          AcpBuiltinProviderIds.claudeAgent,
        )).configOptions,
        {'model': 'opus', 'effort': 'high'},
      );
    });

    test('SecureTransferService remaps remembered agent config on migration import', () async {
      final sourceHostId = await hostRepository.insert(
        HostsCompanion.insert(
          label: 'Exported host',
          hostname: 'export.example.com',
          username: 'dev',
        ),
      );
      await store.saveConfigOptions(
        sourceHostId,
        AcpBuiltinProviderIds.claudeAgent,
        const {'selected_model': 'opus', 'effort': 'high', 'sandbox': 'ask'},
        optionOrder: const ['selected_model', 'effort', 'sandbox'],
        permissionOptionIds: const {'sandbox'},
      );

      final sourceSecrets = SecretEncryptionService.forTesting();
      final sourceTransfer = SecureTransferService(
        db,
        KeyRepository(db, sourceSecrets),
        hostRepository,
      );
      final data = await sourceTransfer.createMigrationData();

      final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(targetDb.close);
      final targetSecrets = SecretEncryptionService.forTesting();
      final targetHostRepo = HostRepository(targetDb, targetSecrets);
      // Pre-insert an existing host so imported host gets a different id.
      await targetHostRepo.insert(
        HostsCompanion.insert(
          label: 'Existing host',
          hostname: 'existing.example.com',
          username: 'dev',
        ),
      );
      final targetTransfer = SecureTransferService(
        targetDb,
        KeyRepository(targetDb, targetSecrets),
        targetHostRepo,
      );
      await targetTransfer.importMigrationData(
        data: data,
        mode: MigrationImportMode.merge,
      );

      final targetHosts = await targetHostRepo.getAll();
      final importedHost = targetHosts.firstWhere(
        (h) => h.hostname == 'export.example.com',
      );
      expect(importedHost.id, isNot(sourceHostId));
      final targetStore = AcpAgentConfigStore(SettingsService(targetDb));
      final importedPrefs = await targetStore.read(
        importedHost.id,
        AcpBuiltinProviderIds.claudeAgent,
      );
      expect(
        importedPrefs.configOptions.entries
            .map((e) => (e.key, e.value))
            .toList(),
        [('selected_model', 'opus'), ('effort', 'high'), ('sandbox', 'ask')],
      );
      expect(importedPrefs.permissionOptionIds, {'sandbox'});
    });
  });

  group('AcpSessionManager config memory', () {
    late AppDatabase db;
    late SettingsService settings;
    late AcpAgentConfigStore configStore;
    late AcpRecentSessionsService recents;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(db);
      configStore = AcpAgentConfigStore(settings);
      recents = AcpRecentSessionsService(settings);
    });

    tearDown(() async {
      await db.close();
    });

    AcpSessionManager buildManager(
      FakeAcpBridgeConnector connector, {
      AcpSavedChatStore? savedChats,
    }) {
      final manager = AcpSessionManager(
        savedChats: savedChats,
        connector: connector,
        recentSessions: recents,
        agentConfig: configStore,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(manager.dispose);
      return manager;
    }

    Future<AcpSessionKey> startNew(
      AcpSessionManager manager, {
      int hostId = 1,
      String providerId = AcpBuiltinProviderIds.claudeAgent,
      bool autoApprovePermissions = false,
      AcpPermissionPolicy? permissionPolicy,
      AcpSessionWorkspaceOptions? workspace,
      ValueChanged<AcpSessionKey>? onSessionPublished,
    }) async {
      final result = await manager.startNewSession(
        hostId: hostId,
        providerId: providerId,
        cwd: '~',
        autoApprovePermissions: autoApprovePermissions,
        permissionPolicy: permissionPolicy,
        workspace: workspace,
        onSessionPublished: onSessionPublished,
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    test(
      'remembers and restores configOptions in model-first order on agents '
      'without session/options, unlocking model-dependent effort choices',
      () async {
        final sessionOptions = <String, List<Map<String, Object?>>>{};
        final calls = <(String bridgeId, String configId, Object value)>[];
        var nextSession = 0;

        List<Map<String, Object?>> optionsForModel(
          String model, {
          String effort = 'medium',
          bool fast = false,
        }) => [
          {
            'id': 'effort',
            'name': 'Effort',
            'category': 'thought_level',
            'type': 'select',
            'currentValue': effort,
            'options': [
              {'value': 'low', 'name': 'Low'},
              {'value': 'medium', 'name': 'Medium'},
              if (model == 'opus') {'value': 'max', 'name': 'Max'},
            ],
          },
          {
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'type': 'select',
            'currentValue': model,
            'options': [
              {'value': 'sonnet', 'name': 'Sonnet'},
              {'value': 'opus', 'name': 'Opus'},
            ],
          },
          {
            'id': 'fast',
            'name': 'Fast mode',
            'type': 'boolean',
            'currentValue': fast,
          },
        ];

        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, bridgeId, _, {required takeOver}) =>
              FakeAcpTransport(
                onRequest: (transport, id, method, params) {
                  if (method == 'session/new') {
                    final sessionId = 'session-${++nextSession}';
                    final initial = optionsForModel('sonnet');
                    sessionOptions[sessionId] = initial;
                    transport.reply(id, {
                      'sessionId': sessionId,
                      'configOptions': initial,
                    });
                    return true;
                  }
                  if (method == 'session/set_config_option') {
                    final sessionId = params['sessionId']! as String;
                    final configId = params['configId']! as String;
                    final value = params['value']!;
                    calls.add((bridgeId, configId, value));
                    final current = sessionOptions[sessionId]!;
                    final curModel =
                        current.firstWhere(
                              (o) => o['id'] == 'model',
                            )['currentValue']!
                            as String;
                    final curEffort =
                        current.firstWhere(
                              (o) => o['id'] == 'effort',
                            )['currentValue']!
                            as String;
                    final curFast =
                        current.firstWhere(
                              (o) => o['id'] == 'fast',
                            )['currentValue']!
                            as bool;
                    final updated = optionsForModel(
                      configId == 'model' ? value as String : curModel,
                      effort: configId == 'effort'
                          ? value as String
                          : curEffort,
                      fast: configId == 'fast' ? value as bool : curFast,
                    );
                    sessionOptions[sessionId] = updated;
                    transport.reply(id, {'configOptions': updated});
                    return true;
                  }
                  return false;
                },
              ),
        );
        final manager = buildManager(connector);

        // First session: user picks opus, then max effort, then fast mode.
        final firstKey = await startNew(manager);
        await manager.setConfigOption(
          firstKey,
          configId: 'model',
          value: 'opus',
        );
        await manager.setConfigOption(
          firstKey,
          configId: 'effort',
          value: 'max',
        );
        await manager.setConfigOption(firstKey, configId: 'fast', value: true);

        calls.clear();

        // Second session on same host and provider restores all three,
        // applying model before effort so 'max' becomes valid.
        final secondKey = await startNew(manager);
        expect(calls, [
          (secondKey.bridgeId, 'model', 'opus'),
          (secondKey.bridgeId, 'effort', 'max'),
          (secondKey.bridgeId, 'fast', true),
        ]);
        final secondState = manager.state.byKeyValue(secondKey.value)!;
        expect(
          (secondState.configOptions.firstWhere(
            (o) => o.id == 'model',
          ) as AcpSelectConfigOption).currentValue,
          'opus',
        );
        expect(
          (secondState.configOptions.firstWhere(
            (o) => o.id == 'effort',
          ) as AcpSelectConfigOption).currentValue,
          'max',
        );
        expect(
          (secondState.configOptions.firstWhere(
            (o) => o.id == 'fast',
          ) as AcpBooleanConfigOption).currentValue,
          isTrue,
        );

        // Different host and different agent on host 1 stay isolated.
        calls.clear();
        await startNew(manager, hostId: 2);
        await startNew(manager, providerId: AcpBuiltinProviderIds.codex);
        expect(calls, isEmpty);
      },
    );

    test(
      'does not offer or restore Copilot Fusion while Copilot is offline, and '
      'offers it again once GitHub models are listed',
      () async {
        await configStore.saveConfigOption(
          1,
          AcpBuiltinProviderIds.copilotCli,
          configId: 'model',
          value: 'auto',
        );
        const fusion = {
          'value': 'auto',
          'name': 'Auto',
          'description': 'Let Copilot pick the best model',
        };
        const own = {
          'value': 'ollama/qwen',
          'name': 'Qwen',
          'description': 'Qwen',
        };
        List<Map<String, Object?>> modelOption(
          List<Map<String, Object?>> values,
        ) => [
          {
            'id': 'model',
            'name': 'Model',
            'category': 'model',
            'type': 'select',
            'currentValue': 'ollama/qwen',
            'options': values,
          },
        ];
        late FakeAcpTransport agent;
        final manager = buildManager(
          FakeAcpBridgeConnector(
            workingDirectoryResolver: (
              _,
              cwd, {
              required trustAbsolute,
            }) async => '/home/test',
            transportFactory: (_, _, _, {required takeOver}) =>
                agent = FakeAcpTransport(
                  onRequest: (transport, id, method, params) {
                    if (method != 'session/new') return false;
                    transport.reply(id, {
                      'sessionId': 's-1',
                      'configOptions': modelOption([fusion, own]),
                      'models': {
                        'currentModelId': 'ollama/qwen',
                        'availableModels': [
                          for (final model in [fusion, own])
                            {
                              'modelId': model['value'],
                              'name': model['name'],
                              'description': model['description'],
                            },
                        ],
                      },
                    });
                    return true;
                  },
                ),
          ),
        );
        final key = await startNew(
          manager,
          providerId: AcpBuiltinProviderIds.copilotCli,
        );
        AcpSessionState session() => manager.state.byKeyValue(key.value)!;
        Future<void> report(List<Map<String, Object?>> values) async {
          agent.notify('session/update', {
            'sessionId': 's-1',
            'update': {
              'sessionUpdate': 'config_option_update',
              'configOptions': modelOption(values),
            },
          });
          await pumpEventQueue();
        }

        List<String> offered() => [
          for (final value
              in (session().configOptions.single as AcpSelectConfigOption)
                  .options)
            value.value,
        ];

        expect(offered(), ['ollama/qwen']);
        expect(session().modelState!.availableModels.map((model) => model.id), [
          'ollama/qwen',
        ]);
        expect(agent.methods, isNot(contains('session/set_config_option')));

        await report([fusion, own]);
        expect(offered(), ['ollama/qwen']);

        await report([
          fusion,
          {
            'value': 'claude-sonnet-5.5',
            'name': 'Claude Sonnet 5.5',
            'description': 'Versatile · Medium cost',
          },
          own,
        ]);
        expect(offered(), ['auto', 'claude-sonnet-5.5', 'ollama/qwen']);
      },
    );

    test(
      'drops Copilot Fusion from a legacy model list once an offline Copilot '
      'switches away from it',
      () async {
        late FakeAcpTransport agent;
        final manager = buildManager(
          FakeAcpBridgeConnector(
            workingDirectoryResolver: (
              _,
              cwd, {
              required trustAbsolute,
            }) async => '/home/test',
            transportFactory: (_, _, _, {required takeOver}) =>
                agent = FakeAcpTransport(
                  onRequest: (transport, id, method, params) {
                    if (method != 'session/new') return false;
                    transport.reply(id, {
                      'sessionId': 's-1',
                      'models': {
                        'currentModelId': 'auto',
                        'availableModels': [
                          {'modelId': 'auto', 'name': 'Auto'},
                          {'modelId': 'ollama/qwen', 'name': 'Qwen'},
                        ],
                      },
                    });
                    return true;
                  },
                ),
          ),
        );
        final key = await startNew(
          manager,
          providerId: AcpBuiltinProviderIds.copilotCli,
        );
        List<String> offered() => [
          for (final model
              in manager.state
                  .byKeyValue(key.value)!
                  .modelState!
                  .availableModels)
            model.id,
        ];
        expect(offered(), ['auto', 'ollama/qwen']);

        agent.notify('session/update', {
          'sessionId': 's-1',
          'update': {
            'sessionUpdate': 'current_model_update',
            'currentModelId': 'ollama/qwen',
          },
        });
        await pumpEventQueue();
        expect(offered(), ['ollama/qwen']);
      },
    );

    test(
      'applies remembered config before draining prompts queued during setup',
      () async {
        await configStore.saveConfigOption(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          configId: 'model',
          value: 'opus',
        );
        final order = <String>[];
        final releaseNew = Completer<void>();
        final promptSent = Completer<void>();

        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            onRequest: (transport, id, method, params) async {
              if (method == 'session/new') {
                await releaseNew.future;
                order.add('session/new');
                transport.reply(id, {
                  'sessionId': 's-1',
                  'configOptions': _defaultConfigOptions,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                order.add('set:${params['configId']}=${params['value']}');
                transport.reply(id, {
                  'configOptions': _applyOptionChange(
                    _defaultConfigOptions,
                    params['configId']! as String,
                    params['value']!,
                  ),
                });
                return true;
              }
              if (method == 'session/prompt') {
                order.add('session/prompt');
                transport.reply(id, {'stopReason': 'end_turn'});
                if (!promptSent.isCompleted) promptSent.complete();
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);

        final published = Completer<AcpSessionKey>();
        final launch = startNew(
          manager,
          onSessionPublished: (key) {
            if (!published.isCompleted) published.complete(key);
          },
        );
        final provisionalKey = await published.future;
        unawaited(manager.prompt(provisionalKey, [const AcpTextContent('hi')]));
        await pumpAcpEventLoop();

        releaseNew.complete();
        await launch;
        await promptSent.future;

        expect(order, ['session/new', 'set:model=opus', 'session/prompt']);
      },
    );

    test('skips stale saved values and survives option apply errors', () async {
      await configStore.saveConfigOptions(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        const {
          'model': 'removed-model',
          'effort': 'high',
          'fast': true,
          'unknown-opt': 'x',
        },
      );
      final attempted = <String>[];

      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 's-1',
                'configOptions': _defaultConfigOptions,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              final configId = params['configId']! as String;
              attempted.add(configId);
              if (configId == 'effort') {
                transport.replyError(id, -32602, 'Invalid effort');
                return true;
              }
              transport.reply(id, {
                'configOptions': _applyOptionChange(
                  _defaultConfigOptions,
                  configId,
                  params['value']!,
                ),
              });
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final key = await startNew(manager);

      expect(attempted, ['effort', 'fast']);
      final session = manager.state.byKeyValue(key.value)!;
      expect(
        (session.configOptions.firstWhere(
          (o) => o.id == 'fast',
        ) as AcpBooleanConfigOption).currentValue,
        isTrue,
      );
      expect(session.warning, isNull);
    });

    test('sends remembered options on session/new when session/options is '
        'supported, lets explicit picks override, and does not warn for stale '
        'remembered values', () async {
      await configStore.saveConfigOptions(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        const {'effort': 'high', 'model': 'opus', 'stale': 'gone'},
      );
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          agentCapabilities: const {
            'loadSession': true,
            'sessionCapabilities': {'options': <String, Object?>{}},
          },
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              // Applies model + effort, ignores stale.
              transport.reply(id, {
                'sessionId': 's-1',
                'configOptions': [
                  {..._defaultConfigOptions[0], 'currentValue': 'low'},
                  {..._defaultConfigOptions[1], 'currentValue': 'opus'},
                  _defaultConfigOptions[2],
                ],
              });
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final key = await startNew(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          initialConfigOptions: const {'effort': 'low'},
        ),
      );

      final transport = connector.transports[key.bridgeId]!;
      final sent = transport.paramsFor('session/new').single;
      expect(sent['configOptions'], [
        {'configId': 'model', 'value': 'opus'},
        {'configId': 'effort', 'value': 'low'},
        {'configId': 'stale', 'value': 'gone'},
      ]);
      // No post-new set_config_option RPCs when session/options is supported.
      expect(transport.paramsFor('session/set_config_option'), isEmpty);
      // Stale remembered option does not trigger a user-facing warning.
      expect(manager.state.byKeyValue(key.value)!.warning, isNull);
    });

    test('remembers and restores legacy setModel and setMode', () async {
      final legacyCalls = <(String method, String sessionId, String value)>[];
      var nextSession = 0;
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'legacy-${++nextSession}',
                'models': {
                  'currentModelId': 'gpt-5',
                  'availableModels': [
                    {'modelId': 'gpt-5', 'name': 'GPT-5'},
                    {'modelId': 'gpt-5-codex', 'name': 'GPT-5 Codex'},
                  ],
                },
                'modes': {
                  'currentModeId': 'medium',
                  'availableModes': [
                    {'id': 'low', 'name': 'Low'},
                    {'id': 'medium', 'name': 'Medium'},
                    {'id': 'high', 'name': 'High'},
                  ],
                },
              });
              return true;
            }
            if (method == 'session/set_model' || method == 'session/set_mode') {
              legacyCalls.add((
                method,
                params['sessionId']! as String,
                (params['modelId'] ?? params['modeId'])! as String,
              ));
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);

      final firstKey = await startNew(
        manager,
        providerId: AcpBuiltinProviderIds.codex,
      );
      await manager.setModel(firstKey, 'gpt-5-codex');
      await manager.setMode(firstKey, 'high');

      legacyCalls.clear();

      final secondKey = await startNew(
        manager,
        providerId: AcpBuiltinProviderIds.codex,
      );
      expect(legacyCalls, [
        ('session/set_model', 'legacy-2', 'gpt-5-codex'),
        ('session/set_mode', 'legacy-2', 'high'),
      ]);
      final secondState = manager.state.byKeyValue(secondKey.value)!;
      expect(secondState.modelState?.currentModelId, 'gpt-5-codex');
      expect(secondState.modeState?.currentModeId, 'high');
    });

    test(
      'does not overwrite resumed or forked sessions with saved config',
      () async {
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'effort': 'high'},
        );
        final setCalls = <String>[];
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            agentCapabilities: const {
              'loadSession': true,
              'sessionCapabilities': {'fork': <String, Object?>{}},
            },
            onRequest: (transport, id, method, params) {
              if (method == 'session/load') {
                transport.reply(id, {'configOptions': _defaultConfigOptions});
                return true;
              }
              if (method == 'session/fork') {
                transport.reply(id, {
                  'sessionId': 'forked-1',
                  'configOptions': _defaultConfigOptions,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                setCalls.add(params['configId']! as String);
                transport.reply(id, {'configOptions': _defaultConfigOptions});
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);

        final resumed = await manager.resumeProviderSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: 'existing-1',
          cwd: '~',
        );
        expect(resumed, isA<AcpSessionLaunchStarted>());
        final resumedKey = (resumed as AcpSessionLaunchStarted).key;
        expect(setCalls, isEmpty);

        final forked = await manager.forkSession(resumedKey);
        expect(forked, isA<AcpSessionLaunchStarted>());
        expect(setCalls, isEmpty);
      },
    );

    test('flushes early config_option_update before restoring remembered config', () async {
      await configStore.saveConfigOption(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        configId: 'model',
        value: 'opus',
      );
      final setCalls = <(String, Object)>[];
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              // Emits config_option_update before/alongside session/new reply,
              // while session/new itself omits configOptions.
              transport
                ..notify('session/update', {
                  'sessionId': 's-early',
                  'update': {
                    'sessionUpdate': 'config_option_update',
                    'configOptions': _defaultConfigOptions,
                  },
                })
                ..reply(id, {'sessionId': 's-early'});
              return true;
            }
            if (method == 'session/set_config_option') {
              final configId = params['configId']! as String;
              final value = params['value']!;
              setCalls.add((configId, value));
              transport.reply(id, {
                'configOptions': _applyOptionChange(
                  _defaultConfigOptions,
                  configId,
                  value,
                ),
              });
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);

      final key = await startNew(manager);
      expect(setCalls, [('model', 'opus')]);
      final model =
          manager.state
                  .byKeyValue(key.value)!
                  .configOptions
                  .firstWhere((o) => o.id == 'model')
              as AcpSelectConfigOption;
      expect(model.currentValue, 'opus');
    });

    test('does not remember a config option the idle agent refused', () async {
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 's-1',
                'configOptions': _defaultConfigOptions,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              // Agent keeps sonnet instead of opus while idle.
              transport.reply(id, {'configOptions': _defaultConfigOptions});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final key = await startNew(manager);

      await manager.setConfigOption(key, configId: 'model', value: 'opus');
      expect(
        (await configStore.read(1, AcpBuiltinProviderIds.claudeAgent)).isEmpty,
        isTrue,
      );
    });

    test(
      'remembers local permissionPolicy per host and agent without overriding '
      'host YOLO mode or explicit overrides',
      () async {
        var nextSession = 0;
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {'sessionId': 'perm-${++nextSession}'});
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);

        final firstKey = await startNew(manager);
        expect(
          manager.state.byKeyValue(firstKey.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );

        await manager.setPermissionPolicy(
          firstKey,
          AcpPermissionPolicy.autoAcceptEdits,
        );

        // Next window on host 1 (host YOLO off) restores autoAcceptEdits.
        final secondKey = await startNew(manager);
        expect(
          manager.state.byKeyValue(secondKey.value)!.permissionPolicy,
          AcpPermissionPolicy.autoAcceptEdits,
        );

        // Different host and different agent stay at default ask.
        final otherHostKey = await startNew(manager, hostId: 2);
        expect(
          manager.state.byKeyValue(otherHostKey.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
        final otherAgentKey = await startNew(
          manager,
          providerId: AcpBuiltinProviderIds.codex,
        );
        expect(
          manager.state.byKeyValue(otherAgentKey.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );

        // When host YOLO mode is on, do not override it with remembered
        // autoAcceptEdits (or ask).
        final yoloHostKey = await startNew(
          manager,
          autoApprovePermissions: true,
        );
        expect(
          manager.state.byKeyValue(yoloHostKey.value)!.permissionPolicy,
          AcpPermissionPolicy.yolo,
        );

        // Explicit permissionPolicy override (e.g. handoff) wins over saved.
        final explicitKey = await startNew(
          manager,
          permissionPolicy: AcpPermissionPolicy.ask,
        );
        expect(
          manager.state.byKeyValue(explicitKey.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      },
    );

    test('remembers agent permission configOptions when host YOLO is off, and '
        'does not override them when host YOLO is on', () async {
      const optionsWithPermission = <Map<String, Object?>>[
        ..._defaultConfigOptions,
        {
          'id': 'approval_policy',
          'name': 'Approval',
          'category': 'permissions',
          'type': 'select',
          'currentValue': 'yolo',
          'options': [
            {'value': 'ask', 'name': 'Ask'},
            {'value': 'yolo', 'name': 'YOLO'},
          ],
        },
      ];

      final postNewCalls = <(String configId, Object value)>[];
      var nextSession = 0;
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 's-${++nextSession}',
                'configOptions': optionsWithPermission,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              final configId = params['configId']! as String;
              final value = params['value']!;
              postNewCalls.add((configId, value));
              transport.reply(id, {
                'configOptions': _applyOptionChange(
                  optionsWithPermission,
                  configId,
                  value,
                ),
              });
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);

      await configStore.saveConfigOptions(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        const {'model': 'opus', 'approval_policy': 'ask'},
      );

      // Host YOLO on: model restores, saved permission option is skipped.
      await startNew(manager, autoApprovePermissions: true);
      expect(postNewCalls, [('model', 'opus')]);

      // Host YOLO off: both model and saved permission option restore.
      postNewCalls.clear();
      await startNew(manager);
      expect(postNewCalls, [('model', 'opus'), ('approval_policy', 'ask')]);

      // Same behavior on agents advertising session/options, including a
      // permission option whose ID ('sandbox') does not contain 'permission'
      // but whose category is 'permissions'.
      const optionsWithSandbox = <Map<String, Object?>>[
        ..._defaultConfigOptions,
        {
          'id': 'sandbox',
          'name': 'Sandbox',
          'category': 'permissions',
          'type': 'select',
          'currentValue': 'yolo',
          'options': [
            {'value': 'ask', 'name': 'Ask'},
            {'value': 'yolo', 'name': 'YOLO'},
          ],
        },
      ];
      await configStore.saveConfigOptions(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        const {'model': 'opus', 'sandbox': 'ask'},
        permissionOptionIds: const {'sandbox'},
      );
      final optionsConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          agentCapabilities: const {
            'loadSession': true,
            'sessionCapabilities': {'options': <String, Object?>{}},
          },
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'opt-${++nextSession}',
                'configOptions': optionsWithSandbox,
              });
              return true;
            }
            return false;
          },
        ),
      );
      final optionsManager = buildManager(optionsConnector);
      final yoloKey = await startNew(
        optionsManager,
        autoApprovePermissions: true,
      );
      expect(
        optionsConnector.transports[yoloKey.bridgeId]!
            .paramsFor('session/new')
            .single['configOptions'],
        [
          {'configId': 'model', 'value': 'opus'},
        ],
      );

      final normalKey = await startNew(optionsManager);
      expect(
        optionsConnector.transports[normalKey.bridgeId]!
            .paramsFor('session/new')
            .single['configOptions'],
        [
          {'configId': 'model', 'value': 'opus'},
          {'configId': 'approval_policy', 'value': 'ask'},
          {'configId': 'sandbox', 'value': 'ask'},
        ],
      );
    });

    test('persists only agent-confirmed explicit session/new picks, including '
        'default resets', () async {
      await configStore.saveConfigOption(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        configId: 'model',
        value: 'opus',
      );
      var failNext = true;
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          agentCapabilities: const {
            'loadSession': true,
            'sessionCapabilities': {'options': <String, Object?>{}},
          },
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              if (failNext) {
                failNext = false;
                transport.replyError(id, -32000, 'auth required');
                return true;
              }
              // Confirms model reset to default 'sonnet', ignores 'fast'.
              transport.reply(id, {
                'sessionId': 's-confirmed',
                'configOptions': _defaultConfigOptions,
              });
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);

      // Failed launch does not overwrite saved 'opus'.
      final failed = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '~',
        workspace: AcpSessionWorkspaceOptions(
          initialConfigOptions: const {'model': 'sonnet', 'fast': true},
        ),
      );
      expect(failed, isA<AcpSessionLaunchFailed>());
      expect(
        (await configStore.read(
          1,
          AcpBuiltinProviderIds.claudeAgent,
        )).configOptions['model'],
        'opus',
      );

      // Confirmed launch saves 'sonnet' reset and drops ignored 'fast'.
      await startNew(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          initialConfigOptions: const {'model': 'sonnet', 'fast': true},
        ),
      );
      final saved = await configStore.read(
        1,
        AcpBuiltinProviderIds.claudeAgent,
      );
      expect(saved.configOptions, {'model': 'sonnet'});
    });

    test('does not save empty setConfigOption reply when authoritative update '
        'kept the old value', () async {
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 's-empty-reply',
                'configOptions': _defaultConfigOptions,
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              // Agent emits authoritative update keeping 'sonnet' and sends
              // an empty RPC reply.
              transport
                ..notify('session/update', {
                  'sessionId': 's-empty-reply',
                  'update': {
                    'sessionUpdate': 'config_option_update',
                    'configOptions': _defaultConfigOptions,
                  },
                })
                ..reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final key = await startNew(manager);
      await manager.setConfigOption(key, configId: 'model', value: 'opus');
      expect(
        (await configStore.read(1, AcpBuiltinProviderIds.claudeAgent)).isEmpty,
        isTrue,
      );
    });

    test(
      'restores legacy model before generic configOptions so unlocked effort '
      'choices apply',
      () async {
        final calls = <String>[];
        await configStore.saveLegacyModel(
          1,
          AcpBuiltinProviderIds.codex,
          'gpt-5-pro',
        );
        await configStore.saveConfigOption(
          1,
          AcpBuiltinProviderIds.codex,
          configId: 'effort',
          value: 'max',
        );
        List<Map<String, Object?>> effortOptions({
          required bool allowMax,
          String current = 'medium',
        }) => [
          {
            'id': 'effort',
            'name': 'Effort',
            'category': 'thought_level',
            'type': 'select',
            'currentValue': current,
            'options': [
              {'value': 'medium', 'name': 'Medium'},
              if (allowMax) {'value': 'max', 'name': 'Max'},
            ],
          },
        ];
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'hybrid-1',
                  'models': {
                    'currentModelId': 'gpt-5',
                    'availableModels': [
                      {'modelId': 'gpt-5', 'name': 'GPT-5'},
                      {'modelId': 'gpt-5-pro', 'name': 'GPT-5 Pro'},
                    ],
                  },
                  'configOptions': effortOptions(allowMax: false),
                });
                return true;
              }
              if (method == 'session/set_model') {
                calls.add('set_model:${params['modelId']}');
                transport
                  ..notify('session/update', {
                    'sessionId': 'hybrid-1',
                    'update': {
                      'sessionUpdate': 'config_option_update',
                      'configOptions': effortOptions(allowMax: true),
                    },
                  })
                  ..reply(id, const <String, Object?>{});
                return true;
              }
              if (method == 'session/set_config_option') {
                calls.add(
                  'set_config:${params['configId']}=${params['value']}',
                );
                transport.reply(id, {
                  'configOptions': effortOptions(
                    allowMax: true,
                    current: params['value']! as String,
                  ),
                });
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);
        await startNew(manager, providerId: AcpBuiltinProviderIds.codex);
        expect(calls, ['set_model:gpt-5-pro', 'set_config:effort=max']);
      },
    );

    test('suppresses legacy mode only when a matching generic mode or effort '
        'option exists', () async {
      final modeCalls = <String>[];
      await configStore.saveLegacyMode(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        'plan',
      );
      await configStore.saveLegacyMode(1, AcpBuiltinProviderIds.codex, 'high');
      var nextSession = 0;
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              if (++nextSession == 1) {
                // Generic option has category 'mode' but is actually a
                // permission selector: must NOT suppress legacy Plan mode.
                transport.reply(id, {
                  'sessionId': 'claude-mode',
                  'configOptions': [
                    {
                      'id': 'approval_mode',
                      'name': 'Approval',
                      'category': 'mode',
                      'type': 'select',
                      'currentValue': 'ask',
                      'options': [
                        {'value': 'ask', 'name': 'Ask'},
                        {'value': 'yolo', 'name': 'YOLO'},
                      ],
                    },
                  ],
                  'modes': {
                    'currentModeId': 'build',
                    'availableModes': [
                      {'id': 'build', 'name': 'Build'},
                      {'id': 'plan', 'name': 'Plan'},
                    ],
                  },
                });
              } else {
                // Generic effort option MUST suppress legacy effort mode.
                transport.reply(id, {
                  'sessionId': 'codex-mode',
                  'configOptions': [
                    {
                      'id': 'effort',
                      'name': 'Effort',
                      'category': 'thought_level',
                      'type': 'select',
                      'currentValue': 'medium',
                      'options': [
                        {'value': 'medium', 'name': 'Medium'},
                        {'value': 'high', 'name': 'High'},
                      ],
                    },
                  ],
                  'modes': {
                    'currentModeId': 'medium',
                    'availableModes': [
                      {'id': 'low', 'name': 'Low'},
                      {'id': 'medium', 'name': 'Medium'},
                      {'id': 'high', 'name': 'High'},
                    ],
                  },
                });
              }
              return true;
            }
            if (method == 'session/set_mode') {
              modeCalls.add('${params['sessionId']}:${params['modeId']}');
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      await startNew(manager);
      await startNew(manager, providerId: AcpBuiltinProviderIds.codex);
      expect(modeCalls, ['claude-mode:plan']);
    });

    test(
      'preserves host YOLO protection when restarting an empty session',
      () async {
        const optionsWithSandbox = <Map<String, Object?>>[
          ..._defaultConfigOptions,
          {
            'id': 'sandbox',
            'name': 'Sandbox',
            'category': 'permissions',
            'type': 'select',
            'currentValue': 'yolo',
            'options': [
              {'value': 'ask', 'name': 'Ask'},
              {'value': 'yolo', 'name': 'YOLO'},
            ],
          },
        ];
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'sandbox': 'ask'},
          permissionOptionIds: const {'sandbox'},
        );
        final setCalls = <String>[];
        var nextSession = 0;
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'restart-${++nextSession}',
                  'configOptions': optionsWithSandbox,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                setCalls.add('${params['configId']}=${params['value']}');
                transport.reply(id, {
                  'configOptions': _applyOptionChange(
                    optionsWithSandbox,
                    params['configId']! as String,
                    params['value']!,
                  ),
                });
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);
        final key = await startNew(manager, autoApprovePermissions: true);
        expect(setCalls, ['model=opus']);

        setCalls.clear();
        final restarted = await manager.restartSession(key);
        expect(restarted, isA<AcpSessionLaunchStarted>());
        expect(setCalls, ['model=opus']);
      },
    );

    test(
      'skips saved permissionOptionIds on YOLO host even when new session '
      'omits category, and clears one-time initialConfigOptions on restart',
      () async {
        const optionsWithoutCategory = <Map<String, Object?>>[
          ..._defaultConfigOptions,
          {
            'id': 'sandbox',
            'name': 'Sandbox',
            'type': 'select',
            'currentValue': 'yolo',
            'options': [
              {'value': 'ask', 'name': 'Ask'},
              {'value': 'yolo', 'name': 'YOLO'},
            ],
          },
        ];
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'sandbox': 'ask'},
          permissionOptionIds: const {'sandbox'},
        );
        final setCalls = <String>[];
        final newPayloads = <Object?>[];
        var nextSession = 0;
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            agentCapabilities: const {
              'loadSession': true,
              'sessionCapabilities': {'options': <String, Object?>{}},
            },
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                newPayloads.add(params['configOptions']);
                var opts = optionsWithoutCategory;
                final sent = params['configOptions'];
                if (sent is List) {
                  for (final entry in sent.whereType<Map>()) {
                    opts = _applyOptionChange(
                      opts,
                      entry['configId']! as String,
                      entry['value']!,
                    );
                  }
                }
                transport.reply(id, {
                  'sessionId': 's-${++nextSession}',
                  'configOptions': opts,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                setCalls.add('${params['configId']}=${params['value']}');
                transport.reply(id, {
                  'configOptions': _applyOptionChange(
                    optionsWithoutCategory,
                    params['configId']! as String,
                    params['value']!,
                  ),
                });
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);

        final key = await startNew(
          manager,
          autoApprovePermissions: true,
          workspace: AcpSessionWorkspaceOptions(
            initialConfigOptions: const {'model': 'sonnet'},
          ),
        );
        await manager.setConfigOption(key, configId: 'model', value: 'opus');
        newPayloads.clear();
        setCalls.clear();

        final restarted = await manager.restartSession(key);
        expect(restarted, isA<AcpSessionLaunchStarted>());
        expect(newPayloads.single, [
          {'configId': 'model', 'value': 'opus'},
        ]);
        expect(setCalls, isEmpty);
      },
    );

    group('Antigravity permissions', () {
      const providerId = AcpBuiltinProviderIds.antigravity;
      const modes = ['default', 'accept-edits', 'auto', 'plan'];
      List<Map<String, Object?>> options(String current) => [
        {
          'id': 'mode',
          'name': 'Mode',
          'category': 'mode',
          'type': 'select',
          'currentValue': current,
          'options': [
            for (final mode in modes) {'value': mode, 'name': mode},
          ],
        },
      ];

      FakeAcpBridgeConnector connector({
        String initialMode = 'default',
        bool legacyOnly = false,
        bool keepDefault = false,
        bool reportConfig = false,
        String? modeReply,
        bool Function()? failLoad,
        void Function(FakeAcpTransport, Object)? onEdits,
        void Function(FakeAcpTransport, Object)? onDefault,
        void Function(FakeAcpTransport, Object)? onEffort,
        bool replayModes = false,
        Completer<void Function()>? pendingPrompt,
        bool initialOptions = false,
        MonkeyMuxAcpBridgeMetadata Function(String)? metadataBuilder,
      }) => FakeAcpBridgeConnector(
        metadataBuilder: metadataBuilder,
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/repo',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          autoReplyPrompt: true,
          agentCapabilities: {
            'loadSession': true,
            if (initialOptions)
              'sessionCapabilities': {'options': <String, Object?>{}},
          },
          onRequest: (wire, id, method, params) {
            if (method == 'session/set_mode') {
              if (reportConfig) {
                wire.notify('session/update', {
                  'sessionId': 'agy',
                  'update': {
                    'sessionUpdate': 'config_option_update',
                    'configOptions': options('default'),
                  },
                });
              }
              if (keepDefault) {
                wire.notify('session/update', {
                  'sessionId': 'agy',
                  'update': {
                    'sessionUpdate': 'current_mode_update',
                    'currentModeId': 'default',
                  },
                });
              }
              wire.reply(id, <String, Object?>{'currentModeId': ?modeReply});
              return true;
            }
            if (method == 'session/load' && failLoad?.call() == true) {
              wire.replyError(id, -32603, 'Load failed');
              return true;
            }
            if (method == 'session/new' || method == 'session/load') {
              if (replayModes && method == 'session/load') {
                for (final mode in ['auto', 'default']) {
                  wire.notify('session/update', {
                    'sessionId': 'agy',
                    'update': {
                      'sessionUpdate': 'config_option_update',
                      'configOptions': options(mode),
                    },
                  });
                }
              }
              // agy starts in Default even on a new process loading history.
              final picks = params['configOptions'] as List?;
              final current =
                  picks
                          ?.whereType<Map>()
                          .where((p) => p['configId'] == 'mode')
                          .firstOrNull?['value']
                      as String? ??
                  initialMode;
              wire.reply(id, {
                'sessionId': 'agy',
                if (!legacyOnly) 'configOptions': options(current),
                'modes': {
                  'currentModeId': current,
                  'availableModes': [
                    for (final mode in modes) {'id': mode, 'name': mode},
                  ],
                },
              });
              return true;
            }
            if (method == 'session/prompt' && pendingPrompt != null) {
              pendingPrompt.complete(
                () => wire.reply(id, {'stopReason': 'end_turn'}),
              );
              return true;
            }
            if (method == 'session/set_config_option') {
              if (params['configId'] == 'effort' && onEffort != null) {
                onEffort(wire, id);
                return true;
              }
              if (params['value'] == 'default' && onDefault != null) {
                onDefault(wire, id);
                return true;
              }
              if (params['value'] == 'accept-edits' && onEdits != null) {
                onEdits(wire, id);
                return true;
              }
              wire.reply(id, {
                'configOptions': options(params['value']! as String),
              });
              return true;
            }
            return false;
          },
        ),
      );

      for (final legacy in [false, true]) {
        test(
          'does not trust another provider with identical modes (legacy $legacy)',
          () async {
            final manager = buildManager(connector(legacyOnly: legacy));
            final key = await startNew(manager);
            if (legacy) {
              await manager.setMode(key, 'auto');
            } else {
              await manager.setConfigOption(
                key,
                configId: 'mode',
                value: 'auto',
              );
            }
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              AcpPermissionPolicy.ask,
            );
          },
        );
        test(
          'a confirmed Default replaces Auto across APIs (legacy $legacy)',
          () async {
            final first = buildManager(connector(legacyOnly: legacy));
            final key = await startNew(first, providerId: providerId);
            if (legacy) {
              await first.setMode(key, 'auto');
            } else {
              await first.setConfigOption(key, configId: 'mode', value: 'auto');
            }
            final second = buildManager(connector(legacyOnly: !legacy));
            final next = await startNew(second, providerId: providerId);
            expect(
              second.state.byKeyValue(next.value)!.permissionPolicy,
              AcpPermissionPolicy.autoAcceptEdits,
            );
            if (legacy) {
              await second.setConfigOption(
                next,
                configId: 'mode',
                value: 'default',
              );
            } else {
              await second.setMode(next, 'default');
            }
            final last = await startNew(first, providerId: providerId);
            expect(
              first.state.byKeyValue(last.value)!.permissionPolicy,
              AcpPermissionPolicy.ask,
            );
          },
        );
      }

      for (final rpcError in [true, false]) {
        test(
          'refused Accept edits leaves Ask active (RPC error $rpcError)',
          () async {
            final bridge = connector(
              onEdits: (wire, id) {
                if (rpcError) {
                  wire.replyError(id, -32602, 'Refused');
                } else {
                  wire.reply(id, {'configOptions': options('default')});
                }
              },
            );
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            await expectLater(
              manager.setPermissionPolicy(
                key,
                AcpPermissionPolicy.autoAcceptEdits,
              ),
              throwsA(rpcError ? isA<AcpRemoteException>() : isA<StateError>()),
            );
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              AcpPermissionPolicy.ask,
            );
            expect(
              (await configStore.read(1, providerId)).permissionPolicy,
              isNot(AcpPermissionPolicy.autoAcceptEdits),
            );
          },
        );
      }

      test(
        'Ask follows an outstanding edit request and is remembered last',
        () async {
          final pending = Completer<void Function()>();
          final bridge = connector(
            onEdits: (wire, id) => pending.complete(
              () => wire.reply(id, {'configOptions': options('accept-edits')}),
            ),
          );
          final manager = buildManager(bridge);
          final key = await startNew(manager, providerId: providerId);
          final edits = manager.setPermissionPolicy(
            key,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          final confirm = await pending.future;
          final before = manager.state.byKeyValue(key.value)!.permissionPolicy;
          final ask = manager.setPermissionPolicy(key, AcpPermissionPolicy.ask);
          await Future<void>.delayed(Duration.zero);
          confirm();
          await Future.wait([edits, ask]);
          expect(before, AcpPermissionPolicy.ask);
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
          expect(
            (await configStore.read(1, providerId)).configOptions['mode'],
            'default',
          );
          expect(
            (await configStore.read(1, providerId)).permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test(
        'Default clears local edit permission even when leaving Plan',
        () async {
          final manager = buildManager(connector());
          final key = await startNew(manager, providerId: providerId);
          await manager.setConfigOption(key, configId: 'mode', value: 'plan');
          await manager.setPermissionPolicy(
            key,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          await manager.setConfigOption(
            key,
            configId: 'mode',
            value: 'default',
          );
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
          expect(
            (await configStore.read(1, providerId)).permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      for (final mode in ['accept-edits', 'default', 'plan']) {
        for (final initial in [false, true]) {
          test(
            'empty restart keeps $mode when another chat saved Auto (initial options $initial)',
            () async {
              final bridge = connector(initialOptions: initial);
              final manager = buildManager(bridge);
              final key = await startNew(manager, providerId: providerId);
              await manager.setConfigOption(key, configId: 'mode', value: mode);
              await configStore.saveConfigOption(
                1,
                providerId,
                configId: 'mode',
                value: 'auto',
              );
              final result = await manager.restartSession(key);
              expect(result, isA<AcpSessionLaunchStarted>());
              final wire = bridge.transportList.last;
              expect(wire.methods, contains('session/new'));
              final selections = initial
                  ? (wire.paramsFor('session/new').single['configOptions']!
                            as List)
                        .whereType<Map>()
                  : wire.paramsFor('session/set_config_option');
              expect(
                selections.map((p) => p['value']),
                initial || mode != 'default' ? [mode] : <String>[],
              );
              expect(
                (await configStore.read(1, providerId)).configOptions['mode'],
                'auto',
              );
            },
          );
        }
      }
      for (final rpcError in [false, true]) {
        test('Ask reports a refused downgrade (error $rpcError)', () async {
          final manager = buildManager(
            connector(
              onDefault: (wire, id) {
                if (rpcError) {
                  wire.replyError(id, -32602, 'Refused');
                } else {
                  wire.reply(id, {'configOptions': options('auto')});
                }
              },
            ),
          );
          final key = await startNew(manager, providerId: providerId);
          await manager.setConfigOption(key, configId: 'mode', value: 'auto');
          await expectLater(
            manager.setPermissionPolicy(key, AcpPermissionPolicy.ask),
            throwsStateError,
          );
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          expect(
            (await configStore.read(1, providerId)).configOptions['mode'],
            'auto',
          );
        });
      }

      test(
        'an unconfirmed edit selection during a turn grants nothing',
        () async {
          final pending = Completer<void Function()>();
          final manager = buildManager(
            connector(
              pendingPrompt: pending,
              onEdits: (wire, id) {
                wire.reply(id, {'configOptions': options('default')});
              },
            ),
          );
          final key = await startNew(manager, providerId: providerId);
          final turn = manager.prompt(key, const [AcpTextContent('Hello')]);
          final finish = await pending.future;
          try {
            await expectLater(
              manager.setPermissionPolicy(
                key,
                AcpPermissionPolicy.autoAcceptEdits,
              ),
              throwsStateError,
            );
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              AcpPermissionPolicy.ask,
            );
            expect(
              (await configStore.read(1, providerId)).configOptions['mode'],
              isNull,
            );
          } finally {
            finish();
            await turn;
          }
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test('a legacy mode reply can decline an edit grant without sending an update', () async {
        final bridge = connector(legacyOnly: true, modeReply: 'default');
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        await manager.setMode(key, 'auto');
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.modeState!.currentModeId, 'default');
        expect(state.permissionPolicy, AcpPermissionPolicy.ask);
        expect(
          (await configStore.read(1, providerId)).configOptions['mode'],
          isNull,
        );
      });

      test('a legacy mode reply can reject an edits-only handoff', () async {
        final bridge = connector(
          legacyOnly: true,
          initialMode: 'auto',
          modeReply: 'auto',
        );
        final manager = buildManager(bridge);
        final key = await startNew(
          manager,
          permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
        );
        final result = await manager.handOffSession(
          key,
          providerId: providerId,
          cwd: '/repo',
          permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
        );
        expect(
          bridge.transportList.last
              .paramsFor('session/set_mode')
              .single['modeId'],
          'accept-edits',
        );
        expect(result, isA<AcpSessionLaunchFailed>());
      });

      test(
        'a restrictive launch preserves a provider-only Auto preference',
        () async {
          final manager = buildManager(connector(initialOptions: true));
          final first = await startNew(manager, providerId: providerId);
          await manager.setConfigOption(first, configId: 'mode', value: 'auto');
          final restricted = await startNew(
            manager,
            providerId: providerId,
            workspace: AcpSessionWorkspaceOptions(
              initialConfigOptions: const {'mode': 'plan'},
            ),
          );
          expect(
            manager.state.byKeyValue(restricted.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
          final next = await startNew(manager, providerId: providerId);
          expect(
            (manager.state.byKeyValue(next.value)!.configOptions.single
                    as AcpSelectConfigOption)
                .currentValue,
            'auto',
          );
        },
      );

      test('a config update overrides the legacy acknowledgment', () async {
        final manager = buildManager(connector(reportConfig: true));
        final key = await startNew(manager, providerId: providerId);
        await manager.setMode(key, 'auto');
        final state = manager.state.byKeyValue(key.value)!;
        expect(
          (state.configOptions.single as AcpSelectConfigOption).currentValue,
          'default',
        );
        expect(state.modeState!.currentModeId, 'default');
        expect(state.permissionPolicy, AcpPermissionPolicy.ask);
        expect(
          (await configStore.read(1, providerId)).configOptions['mode'],
          isNull,
        );
      });

      for (final notify in [true, false]) {
        test(
          'a legacy restore keeps the agent-reported Default (notification $notify)',
          () async {
            await configStore.saveConfigOption(
              1,
              providerId,
              configId: 'mode',
              value: 'auto',
            );
            final bridge = connector(
              legacyOnly: true,
              keepDefault: notify,
              modeReply: notify ? null : 'default',
            );
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            expect(
              bridge.transportList.single
                  .paramsFor('session/set_mode')
                  .single['modeId'],
              'auto',
            );
            final state = manager.state.byKeyValue(key.value)!;
            expect(state.modeState!.currentModeId, 'default');
            expect(state.permissionPolicy, AcpPermissionPolicy.ask);
          },
        );
      }
      test('retry after replacement load failure keeps Auto', () async {
        var fail = true;
        final bridge = connector(failLoad: () => fail);
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        await manager.setConfigOption(key, configId: 'mode', value: 'auto');
        await manager.prompt(key, const [AcpTextContent('hi')]);
        await manager.detachSession(key);
        bridge.availableBridges.clear();
        final first = await manager.reconnectSession(
          hostId: 1,
          providerId: providerId,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
          onSessionPublished: (_) {},
        );
        final failed = (first as AcpSessionLaunchFailed).key!;
        fail = false;
        final result = await manager.retrySetup(failed);
        expect(result, isA<AcpSessionLaunchStarted>());
        expect(
          bridge.transportList.last
              .paramsFor('session/set_config_option')
              .single['value'],
          'auto',
        );
      });

      FakeAcpBridgeConnector recoveryConnector({
        String? mode,
        AcpPermissionPolicy? policy,
        bool Function()? loaded,
        bool Function()? settledWhen,
      }) => connector(
        metadataBuilder: (id) => id == 'replacement'
            ? MonkeyMuxAcpBridgeMetadata(
                id: id,
                provider: 'Antigravity',
                providerId: providerId,
                commandHash: 'hash',
                state: MonkeyMuxAcpProviderState.running,
                openSessionIds: const {'agy'},
                sessionId: loaded?.call() == true ? 'agy' : null,
                recoveryPending: loaded?.call() != true,
                recoveryMode:
                    settledWhen?.call() == true && loaded?.call() == true
                    ? null
                    : mode,
                permissionPolicy: policy,
                clientCount: 0,
                pendingRequestCount: 0,
                inFlightTurnCount: 0,
                lastActivity: DateTime(2026),
                startedAt: DateTime(2026),
                nextSequence: 1,
              )
            : fakeAcpBridgeMetadata(id),
      );

      for (final (mode, requested, expected) in [
        (null, null, 'accept-edits'),
        ('default', null, 'accept-edits'),
        ('auto', null, 'auto'),
        ('accept-edits', AcpPermissionPolicy.autoAcceptEdits, 'accept-edits'),
        ('auto', AcpPermissionPolicy.ask, 'default'),
      ]) {
        test(
          'recovers $mode with $requested on a device without history',
          () async {
            final bridge = recoveryConnector(
              mode: mode,
              policy: AcpPermissionPolicy.autoAcceptEdits,
            );
            bridge.availableBridges.add('replacement');
            final manager = buildManager(bridge);
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: providerId,
              bridgeId: 'replacement',
              acpSessionId: 'agy',
              cwd: '/repo',
              restoredWindow: true,
              permissionPolicy: requested,
            );
            expect(result, isA<AcpSessionLaunchStarted>());
            final key = (result as AcpSessionLaunchStarted).key;
            final state = manager.state.byKeyValue(key.value)!;
            expect(
              (state.configOptions.single as AcpSelectConfigOption)
                  .currentValue,
              expected,
            );
            expect(
              state.permissionPolicy,
              requested ?? AcpPermissionPolicy.autoAcceptEdits,
            );
          },
        );
      }

      test(
        'finishes interrupted Auto recovery on a still-Default chat',
        () async {
          final bridge = recoveryConnector(
            mode: 'auto',
            policy: AcpPermissionPolicy.autoAcceptEdits,
            loaded: () => true,
          );
          bridge.availableBridges.add('replacement');
          final manager = buildManager(bridge);
          final result = await manager.reconnectSession(
            hostId: 1,
            providerId: providerId,
            bridgeId: 'replacement',
            acpSessionId: 'agy',
            cwd: '/repo',
            restoredWindow: true,
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          final wire = bridge.transportList.last;
          expect(
            wire.paramsFor('session/load').single['_meta'],
            containsPair('monkeyssh', {'restoreMode': 'auto'}),
          );
          expect(
            wire.paramsFor('session/set_config_option').single['value'],
            'auto',
          );
        },
      );

      for (final settled in [true, false]) {
        test(
          'refresh distinguishes a completed load from an interrupted restore (settled $settled)',
          () async {
            late final FakeAcpBridgeConnector bridge;
            bridge = recoveryConnector(
              mode: 'auto',
              policy: AcpPermissionPolicy.autoAcceptEdits,
              loaded: () => bridge.statusCount > 0,
              settledWhen: () => settled,
            );
            bridge.availableBridges.add('replacement');
            final manager = buildManager(bridge);
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: providerId,
              bridgeId: 'replacement',
              acpSessionId: 'agy',
              cwd: '/repo',
              restoredWindow: true,
            );
            expect(result, isA<AcpSessionLaunchStarted>());
            expect(
              bridge.transportList.last
                  .paramsFor('session/set_config_option')
                  .map((p) => p['value']),
              settled ? <String>[] : ['auto'],
            );
            final key = (result as AcpSessionLaunchStarted).key;
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              settled
                  ? AcpPermissionPolicy.ask
                  : AcpPermissionPolicy.autoAcceptEdits,
            );
          },
        );
      }

      test(
        'detached chat on the same bridge finishes interrupted recovery',
        () async {
          var retry = false;
          final bridge = recoveryConnector(
            mode: 'auto',
            policy: AcpPermissionPolicy.autoAcceptEdits,
            loaded: () => true,
            settledWhen: () => !retry,
          );
          bridge.availableBridges.add('replacement');
          final manager = buildManager(bridge);
          Future<AcpSessionLaunchResult> open() => manager.reconnectSession(
            hostId: 1,
            providerId: providerId,
            bridgeId: 'replacement',
            acpSessionId: 'agy',
            cwd: '/repo',
            restoredWindow: true,
          );
          final first = (await open() as AcpSessionLaunchStarted).key;
          await manager.detachSession(first);
          retry = true;
          expect(await open(), isA<AcpSessionLaunchStarted>());
          expect(
            bridge.transportList.last
                .paramsFor('session/set_config_option')
                .map((p) => p['value']),
            ['auto'],
          );
        },
      );

      test('an empty config reply cannot grant edits', () async {
        final bridge = connector(
          onEdits: (wire, id) => wire.reply(id, const <String, Object?>{}),
        );
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        await expectLater(
          manager.setPermissionPolicy(key, AcpPermissionPolicy.autoAcceptEdits),
          throwsStateError,
        );
        expect(
          manager.state.byKeyValue(key.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      for (final legacy in [false, true]) {
        test(
          'remembers a delayed Default confirmation after Ask (legacy $legacy)',
          () async {
            final bridge = connector(
              onDefault: (wire, id) =>
                  wire.reply(id, {'configOptions': options('auto')}),
            );
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            await manager.setConfigOption(key, configId: 'mode', value: 'auto');
            await expectLater(
              manager.setPermissionPolicy(key, AcpPermissionPolicy.ask),
              throwsStateError,
            );
            expect(
              (await configStore.read(1, providerId)).configOptions['mode'],
              'auto',
            );
            bridge.transportList.single.notify('session/update', {
              'sessionId': 'agy',
              'update': legacy
                  ? {
                      'sessionUpdate': 'current_mode_update',
                      'currentModeId': 'default',
                    }
                  : {
                      'sessionUpdate': 'config_option_update',
                      'configOptions': options('default'),
                    },
            });
            await pumpEventQueue(times: 40);
            final reported =
                manager.state.byKeyValue(key.value)!.configOptions.single
                    as AcpSelectConfigOption;
            expect(reported.currentValue, 'default');
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              AcpPermissionPolicy.ask,
            );
            expect(
              (await configStore.read(1, providerId)).configOptions['mode'],
              'default',
            );
          },
        );
      }
      for (final reply in ['auto', 'empty', 'unrelated']) {
        test(
          'rejects an edits-only handoff when the agent keeps Auto ($reply)',
          () async {
            final bridge = connector(
              initialMode: 'auto',
              onEdits: (wire, id) => wire.reply(id, switch (reply) {
                'empty' => const <String, Object?>{},
                'unrelated' => {'configOptions': _defaultConfigOptions},
                _ => {'configOptions': options('auto')},
              }),
            );
            final manager = buildManager(bridge);
            final key = await startNew(
              manager,
              permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
            );
            final result = await manager.handOffSession(
              key,
              providerId: providerId,
              cwd: '/repo',
              permissionPolicy: AcpPermissionPolicy.autoAcceptEdits,
            );
            expect(
              bridge.transportList.last
                  .paramsFor('session/set_config_option')
                  .map((p) => p['value']),
              contains('accept-edits'),
            );
            expect(result, isA<AcpSessionLaunchFailed>());
          },
        );
      }
      for (final (helper, previous, override, expected) in [
        (true, 'default', null, 'accept-edits'),
        (true, 'plan', null, 'accept-edits'),
        (false, 'default', null, 'accept-edits'),
        (false, 'default', AcpPermissionPolicy.ask, 'default'),
      ]) {
        test(
          'legacy edit grant with $previous (helper $helper, override $override)',
          () async {
            final first = buildManager(connector(initialMode: previous));
            final old = await startNew(first, providerId: providerId);
            final saved = _SavedChat(
              first.state
                  .byKeyValue(old.value)!
                  .copyWith(
                    permissionPolicy: helper
                        ? AcpPermissionPolicy.ask
                        : AcpPermissionPolicy.autoAcceptEdits,
                  ),
            );
            final bridge = recoveryConnector(
              policy: AcpPermissionPolicy.autoAcceptEdits,
            );
            final manager = buildManager(bridge, savedChats: saved);
            final key = helper
                ? AcpSessionKey.of(
                    hostId: 1,
                    providerId: providerId,
                    bridgeId: 'replacement',
                    acpSessionId: old.acpSessionId,
                  )
                : old;
            if (helper) {
              bridge.availableBridges.add(key.bridgeId);
              manager.adoptRestoredBridge(
                key,
                previousBridgeIds: [old.bridgeId],
              );
            }
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              restoredWindow: helper,
              permissionPolicy: override,
            );
            final next = (result as AcpSessionLaunchStarted).key;
            final state = manager.state.byKeyValue(next.value)!;
            expect(
              (state.configOptions.single as AcpSelectConfigOption)
                  .currentValue,
              expected,
            );
            expect(
              state.permissionPolicy,
              override ?? AcpPermissionPolicy.autoAcceptEdits,
            );
          },
        );
      }

      for (final cold in [false, true]) {
        test(
          'fresh adapter uses explicit Ask or the saved predecessor (cold $cold)',
          () async {
            final bridge = recoveryConnector();
            final first = buildManager(bridge);
            final old = await startNew(first, providerId: providerId);
            await first.setConfigOption(old, configId: 'mode', value: 'auto');
            await first.detachSession(old);
            final manager = cold
                ? buildManager(
                    bridge,
                    savedChats: _SavedChat(first.state.byKeyValue(old.value)!),
                  )
                : first;
            final key = AcpSessionKey.of(
              hostId: old.hostId,
              providerId: providerId,
              bridgeId: 'replacement',
              acpSessionId: old.acpSessionId,
            );
            bridge.availableBridges.add(key.bridgeId);
            manager.adoptRestoredBridge(key, previousBridgeIds: [old.bridgeId]);
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              restoredWindow: true,
              permissionPolicy: cold ? null : AcpPermissionPolicy.ask,
            );
            expect(result, isA<AcpSessionLaunchStarted>());
            expect(
              manager.state.byKeyValue(key.value)!.permissionPolicy,
              cold
                  ? AcpPermissionPolicy.autoAcceptEdits
                  : AcpPermissionPolicy.ask,
            );
            expect(
              bridge.transportList.last
                  .paramsFor('session/set_config_option')
                  .map((p) => p['value']),
              cold ? ['auto'] : <String>[],
            );
          },
        );
      }
      test(
        'a saved chat can restore Auto after the app and bridge exit',
        () async {
          final first = buildManager(connector());
          final key = await startNew(first, providerId: providerId);
          await first.setConfigOption(key, configId: 'mode', value: 'auto');
          final saved = _SavedChat(first.state.byKeyValue(key.value)!);
          await configStore.saveConfigOption(
            1,
            providerId,
            configId: 'mode',
            value: 'default',
          );
          final bridge = connector();
          final manager = buildManager(bridge, savedChats: saved);
          final result = await manager.reconnectSession(
            hostId: 1,
            providerId: providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          );
          expect(result, isA<AcpSessionLaunchStarted>());
          expect(
            bridge.transportList.single
                .paramsFor('session/set_config_option')
                .map((p) => p['value']),
            ['auto'],
          );
        },
      );

      for (final pick in ['default', 'plan']) {
        test(
          'launching in $pick overrides the edit grant for this chat only',
          () async {
            await configStore.savePermissionPolicy(
              1,
              providerId,
              AcpPermissionPolicy.autoAcceptEdits,
            );
            final bridge = connector(initialOptions: true);
            final manager = buildManager(bridge);
            final key = await startNew(
              manager,
              providerId: providerId,
              workspace: AcpSessionWorkspaceOptions(
                initialConfigOptions: {'mode': pick},
              ),
            );
            final state = manager.state.byKeyValue(key.value)!;
            expect(
              (state.configOptions.single as AcpSelectConfigOption)
                  .currentValue,
              pick,
            );
            expect(state.permissionPolicy, AcpPermissionPolicy.ask);
            expect(
              (await configStore.read(1, providerId)).permissionPolicy,
              AcpPermissionPolicy.autoAcceptEdits,
            );
            final next = await startNew(manager, providerId: providerId);
            expect(
              manager.state.byKeyValue(next.value)!.permissionPolicy,
              AcpPermissionPolicy.autoAcceptEdits,
            );
          },
        );
      }

      test(
        'reopening a read-only chat ignores an unusable saved Auto mode',
        () async {
          final first = buildManager(connector(initialMode: 'auto'));
          final old = await startNew(first, providerId: providerId);
          final saved = _SavedChat(
            first.state
                .byKeyValue(old.value)!
                .copyWith(permissionPolicy: AcpPermissionPolicy.readOnly),
          );
          final manager = buildManager(connector(), savedChats: saved);
          final result = await manager.reconnectSession(
            hostId: 1,
            providerId: providerId,
            bridgeId: old.bridgeId,
            acpSessionId: old.acpSessionId,
            cwd: '/repo',
          );
          final key = (result as AcpSessionLaunchStarted).key;
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.readOnly,
          );
        },
      );

      test(
        'a peer switching legacy Auto to Default drops the edit grant',
        () async {
          final bridge = connector(initialMode: 'auto', legacyOnly: true);
          final manager = buildManager(bridge);
          final key = await startNew(manager, providerId: providerId);
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          bridge.transportList.single.notify('monkeyssh/session/setup', {
            'sessionId': 'agy',
            'modes': {
              'currentModeId': 'default',
              'availableModes': [
                for (final mode in modes) {'id': mode, 'name': mode},
              ],
            },
          });
          await pumpEventQueue();
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test('replayed Auto cannot grant edits on a live Default chat', () async {
        final bridge = FakeAcpBridgeConnector(
          transportFactory: (_, _, _, {required takeOver}) =>
              _ReplayTransport(),
        );
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        final wire = bridge.transportList.single;
        for (final mode in ['auto', 'default']) {
          wire.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'config_option_update',
              'configOptions': options(mode),
            },
          });
        }
        wire.notify('monkeyssh/session/setup', {
          'sessionId': key.acpSessionId,
          'configOptions': options('default'),
        });
        await pumpEventQueue();
        expect(
          manager.state.byKeyValue(key.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      test(
        'historical Auto and Default updates cannot grant edits on load',
        () async {
          final bridge = connector(replayModes: true);
          final manager = buildManager(bridge);
          final result = await manager.reconnectSession(
            hostId: 1,
            providerId: providerId,
            bridgeId: 'expired',
            acpSessionId: 'agy',
            cwd: '/repo',
          );
          final key = (result as AcpSessionLaunchStarted).key;
          await pumpEventQueue();
          expect(bridge.transportList.last.methods, contains('session/load'));
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      for (final partial in [false, true]) {
        test(
          'effort reply preserves confirmed Default (partial $partial)',
          () async {
            final bridge = connector(
              initialMode: 'auto',
              onEffort: (wire, id) {
                if (!partial) {
                  wire.notify('session/update', {
                    'sessionId': 'agy',
                    'update': {
                      'sessionUpdate': 'current_mode_update',
                      'currentModeId': 'default',
                    },
                  });
                }
                wire.reply(id, {
                  'configOptions': [
                    if (!partial) ...options('auto'),
                    {
                      'id': 'effort',
                      'name': 'Effort',
                      'type': 'select',
                      'currentValue': 'high',
                      'options': [
                        {'value': 'high', 'name': 'High'},
                      ],
                    },
                  ],
                });
              },
            );
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            if (partial) {
              await manager.setConfigOption(
                key,
                configId: 'mode',
                value: 'default',
              );
            }
            await manager.setConfigOption(
              key,
              configId: 'effort',
              value: 'high',
            );
            final state = manager.state.byKeyValue(key.value)!;
            expect(
              state.configOptions.whereType<AcpSelectConfigOption>().map(
                (o) => o.currentValue,
              ),
              unorderedEquals(['default', 'high']),
            );
            expect(state.permissionPolicy, AcpPermissionPolicy.ask);
          },
        );
      }

      test(
        'live Default wins over a stale Accept edits config reply',
        () async {
          final bridge = connector(
            onEdits: (wire, id) {
              wire
                ..notify('session/update', {
                  'sessionId': 'agy',
                  'update': {
                    'sessionUpdate': 'current_mode_update',
                    'currentModeId': 'default',
                  },
                })
                ..reply(id, {'configOptions': options('accept-edits')});
            },
          );
          final manager = buildManager(bridge);
          final key = await startNew(manager, providerId: providerId);
          await expectLater(
            manager.setPermissionPolicy(
              key,
              AcpPermissionPolicy.autoAcceptEdits,
            ),
            throwsStateError,
          );
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test(
        'Ask chosen during restore runs after the edit confirmation',
        () async {
          await configStore.savePermissionPolicy(
            1,
            providerId,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          final pending = Completer<void Function()>();
          final bridge = connector(
            onEdits: (wire, id) => pending.complete(
              () => wire.reply(id, {'configOptions': options('accept-edits')}),
            ),
          );
          final manager = buildManager(bridge);
          late AcpSessionKey provisional;
          final opening = startNew(
            manager,
            providerId: providerId,
            onSessionPublished: (key) => provisional = key,
          );
          final confirm = await pending.future;
          final ask = manager.setPermissionPolicy(
            provisional,
            AcpPermissionPolicy.ask,
          );
          await pumpEventQueue();
          confirm();
          final key = await opening;
          await ask;
          expect(
            bridge.transportList.last
                .paramsFor('session/set_config_option')
                .map((p) => p['value']),
            ['accept-edits', 'default'],
          );
          expect(
            manager.state.byKeyValue(key.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
          expect(
            (await configStore.read(1, providerId)).permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test('a refused edit grant never becomes active during setup', () async {
        await configStore.savePermissionPolicy(
          1,
          providerId,
          AcpPermissionPolicy.autoAcceptEdits,
        );
        final pending = Completer<void Function()>();
        final bridge = connector(
          onEdits: (wire, id) =>
              pending.complete(() => wire.replyError(id, -32602, 'Refused')),
        );
        final manager = buildManager(bridge);
        final opening = startNew(
          manager,
          providerId: providerId,
          onSessionPublished: (_) {},
        );
        final refuse = await pending.future;
        final beforeReply = manager.state.sessions.single.permissionPolicy;
        refuse();
        final key = await opening;
        expect(beforeReply, AcpPermissionPolicy.ask);
        expect(
          manager.state.byKeyValue(key.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      test('mode restore timeout leaves the loaded chat available', () async {
        var attempted = false;
        final bridge = connector(
          onEdits: (wire, id) {
            if (wire.methods.contains('session/load')) {
              attempted = true;
              return;
            }
            wire.reply(id, {'configOptions': options('accept-edits')});
          },
        );
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        await manager.setConfigOption(
          key,
          configId: 'mode',
          value: 'accept-edits',
        );
        await manager.prompt(key, const [AcpTextContent('Hello')]);
        // Only the optional restore request will be left unanswered.
        final result = await runZoned(
          () => manager.restartSession(key),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                  zone,
                  duration == const Duration(seconds: 30)
                      ? const Duration(milliseconds: 250)
                      : duration,
                  callback,
                ),
          ),
        );
        expect(attempted, isTrue);
        expect(result, isA<AcpSessionLaunchStarted>());
        final next = (result as AcpSessionLaunchStarted).key;
        expect(
          manager.state.byKeyValue(next.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      for (final explicitAsk in [false, true]) {
        test(
          'reopening an expired chat honors its mode and caller overrides (Ask $explicitAsk)',
          () async {
            final bridge = connector();
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            await manager.setConfigOption(key, configId: 'mode', value: 'auto');
            await manager.prompt(key, const [AcpTextContent('Hello')]);
            await manager.detachSession(key);
            bridge.availableBridges.clear();
            final result = await manager.reconnectSession(
              hostId: 1,
              providerId: providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              permissionPolicy: explicitAsk ? AcpPermissionPolicy.ask : null,
            );
            expect(result, isA<AcpSessionLaunchStarted>());
            final next = (result as AcpSessionLaunchStarted).key;
            expect(
              manager.state.byKeyValue(next.value)!.permissionPolicy,
              explicitAsk
                  ? AcpPermissionPolicy.ask
                  : AcpPermissionPolicy.autoAcceptEdits,
            );
            expect(
              bridge.transportList.last
                  .paramsFor('session/set_config_option')
                  .map((p) => p['value']),
              explicitAsk ? <String>[] : ['auto'],
            );
          },
        );
      }

      test('Auto covers edits and can be turned off with Ask', () async {
        final bridge = connector();
        final manager = buildManager(bridge);
        final key = await startNew(manager, providerId: providerId);
        await manager.setConfigOption(key, configId: 'mode', value: 'auto');
        expect(
          manager.state.byKeyValue(key.value)!.permissionPolicy,
          AcpPermissionPolicy.autoAcceptEdits,
        );
        await manager.setPermissionPolicy(key, AcpPermissionPolicy.ask);
        expect(
          bridge.transportList.single
              .paramsFor('session/set_config_option')
              .map((p) => p['value']),
          ['auto', 'default'],
        );
        final next = await startNew(manager, providerId: providerId);
        expect(
          manager.state.byKeyValue(next.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      test(
        'Auto-accept edits enables edits without enabling Auto commands',
        () async {
          final bridge = connector();
          final manager = buildManager(bridge);
          final key = await startNew(manager, providerId: providerId);
          await manager.setPermissionPolicy(
            key,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          expect(
            bridge.transportList.single
                .paramsFor('session/set_config_option')
                .map((p) => p['value']),
            ['accept-edits'],
          );
        },
      );

      test(
        'restores an edits-only preference saved without a provider mode',
        () async {
          await configStore.savePermissionPolicy(
            1,
            providerId,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          final bridge = connector();
          await startNew(buildManager(bridge), providerId: providerId);
          expect(
            bridge.transportList.single
                .paramsFor('session/set_config_option')
                .map((p) => p['value']),
            ['accept-edits'],
          );
        },
      );

      test(
        'legacy mode changes also clear a previous local edit grant',
        () async {
          final bridge = connector(legacyOnly: true);
          final manager = buildManager(bridge);
          final key = await startNew(manager, providerId: providerId);
          await manager.setPermissionPolicy(
            key,
            AcpPermissionPolicy.autoAcceptEdits,
          );
          await manager.setMode(key, 'default');
          expect(
            bridge.transportList.single
                .paramsFor('session/set_mode')
                .map((p) => p['modeId']),
            ['accept-edits', 'default'],
          );
          final next = await startNew(manager, providerId: providerId);
          expect(
            manager.state.byKeyValue(next.value)!.permissionPolicy,
            AcpPermissionPolicy.ask,
          );
        },
      );

      test('Default supersedes a remembered local edit grant', () async {
        final manager = buildManager(connector());
        final key = await startNew(manager, providerId: providerId);
        await manager.setPermissionPolicy(
          key,
          AcpPermissionPolicy.autoAcceptEdits,
        );
        await manager.setConfigOption(key, configId: 'mode', value: 'default');
        final next = await startNew(manager, providerId: providerId);
        expect(
          manager.state.byKeyValue(next.value)!.permissionPolicy,
          AcpPermissionPolicy.ask,
        );
      });

      for (final mode in ['auto', 'accept-edits']) {
        test(
          'restart restores this chat’s $mode before the next turn',
          () async {
            final bridge = connector();
            final manager = buildManager(bridge);
            final key = await startNew(manager, providerId: providerId);
            await manager.setConfigOption(key, configId: 'mode', value: mode);
            await manager.prompt(key, const [AcpTextContent('Hello')]);
            // Another chat’s preference cannot replace this chat’s mode.
            await configStore.saveConfigOption(
              1,
              providerId,
              configId: 'mode',
              value: 'default',
            );
            final result = await manager.restartSession(key);
            expect(result, isA<AcpSessionLaunchStarted>());
            final wire = bridge.transportList.last;
            expect(wire.methods, contains('session/load'));
            expect(
              wire
                  .paramsFor('session/set_config_option')
                  .map((p) => p['value']),
              [mode],
            );
            expect(
              (await configStore.read(1, providerId)).configOptions['mode'],
              'default',
            );
          },
        );
      }
    });

    test('classifies and selects provider permission options and permission modes', () {
      const claudeMode = AcpSelectConfigOption(
        id: 'mode',
        name: 'Mode',
        category: 'mode',
        currentValue: 'default',
        options: [
          AcpConfigValue(value: 'default', name: 'Default'),
          AcpConfigValue(value: 'acceptEdits', name: 'Accept Edits'),
          AcpConfigValue(value: 'plan', name: 'Plan'),
          AcpConfigValue(value: 'dontAsk', name: "Don't Ask"),
          AcpConfigValue(
            value: 'bypassPermissions',
            name: 'Bypass Permissions',
          ),
        ],
      );
      expect(isAcpPermissionModeOption(claudeMode), isTrue);
      expect(
        selectAcpPermissionOptionValue(claudeMode, AcpPermissionPolicy.yolo),
        'bypassPermissions',
      );
      expect(
        selectAcpPermissionOptionValue(
          claudeMode,
          AcpPermissionPolicy.autoAcceptEdits,
        ),
        'acceptEdits',
      );
      expect(
        selectAcpPermissionOptionValue(
          claudeMode.withCurrentValue('bypassPermissions'),
          AcpPermissionPolicy.ask,
        ),
        'default',
      );
      expect(
        inferAcpPermissionPolicyFromOption(
          claudeMode.withCurrentValue('dontAsk'),
        ),
        AcpPermissionPolicy.ask,
      );
      const dontAskOnly = AcpSelectConfigOption(
        id: 'approval_policy',
        name: 'Approval',
        category: 'permissions',
        currentValue: 'default',
        options: [
          AcpConfigValue(value: 'default', name: 'Default'),
          AcpConfigValue(value: 'dontAsk', name: "Don't Ask"),
        ],
      );
      expect(
        selectAcpPermissionOptionValue(dontAskOnly, AcpPermissionPolicy.yolo),
        isNull,
      );
      expect(
        selectAcpPermissionOptionValue(dontAskOnly, AcpPermissionPolicy.ask),
        'default',
      );

      const codexMode = AcpSelectConfigOption(
        id: 'mode',
        name: 'Mode',
        category: 'mode',
        currentValue: 'auto',
        options: [
          AcpConfigValue(value: 'read-only', name: 'Read Only'),
          AcpConfigValue(value: 'auto', name: 'Agent'),
          AcpConfigValue(value: 'full-access', name: 'Full Access'),
        ],
      );
      expect(isAcpPermissionModeOption(codexMode), isTrue);
      expect(
        selectAcpPermissionOptionValue(codexMode, AcpPermissionPolicy.yolo),
        'full-access',
      );
      expect(
        selectAcpPermissionOptionValue(
          codexMode,
          AcpPermissionPolicy.autoAcceptEdits,
        ),
        'auto',
      );
      // Ask does not trap Codex in read-only when already in interactive auto.
      expect(
        selectAcpPermissionOptionValue(codexMode, AcpPermissionPolicy.ask),
        isNull,
      );
      expect(
        selectAcpPermissionOptionValue(
          codexMode.withCurrentValue('full-access'),
          AcpPermissionPolicy.ask,
        ),
        'auto',
      );

      const readOnlyOrFull = AcpSelectConfigOption(
        id: 'mode',
        name: 'Mode',
        category: 'mode',
        currentValue: 'full-access',
        options: [
          AcpConfigValue(value: 'read-only', name: 'Read Only'),
          AcpConfigValue(value: 'full-access', name: 'Full Access'),
        ],
      );
      expect(
        selectAcpPermissionOptionValue(readOnlyOrFull, AcpPermissionPolicy.ask),
        'read-only',
      );

      const yoloBool = AcpBooleanConfigOption(
        id: 'yolo',
        name: 'Auto-approve',
        category: 'permissions',
        currentValue: false,
      );
      expect(
        selectAcpPermissionOptionValue(yoloBool, AcpPermissionPolicy.yolo),
        isTrue,
      );
      expect(
        selectAcpPermissionOptionValue(
          yoloBool,
          AcpPermissionPolicy.autoAcceptEdits,
        ),
        isFalse,
      );

      const editsBool = AcpBooleanConfigOption(
        id: 'auto_edits',
        name: 'Auto-approve edits',
        category: 'permissions',
        currentValue: false,
      );
      expect(
        selectAcpPermissionOptionValue(
          editsBool,
          AcpPermissionPolicy.autoAcceptEdits,
        ),
        isTrue,
      );
      expect(
        selectAcpPermissionOptionValue(editsBool, AcpPermissionPolicy.ask),
        isFalse,
      );

      const invertedBool = AcpBooleanConfigOption(
        id: 'require_approval',
        name: 'Require approval',
        category: 'permissions',
        currentValue: true,
      );
      expect(
        inferAcpPermissionPolicyFromOption(invertedBool),
        AcpPermissionPolicy.ask,
      );
      expect(
        selectAcpPermissionOptionValue(invertedBool, AcpPermissionPolicy.yolo),
        isFalse,
      );

      const unknownBool = AcpBooleanConfigOption(
        id: 'sandbox',
        name: 'Sandbox',
        category: 'permissions',
        currentValue: true,
      );
      expect(inferAcpPermissionPolicyFromOption(unknownBool), isNull);
      expect(
        selectAcpPermissionOptionValue(unknownBool, AcpPermissionPolicy.yolo),
        isNull,
      );
    });

    test(
      'handOffSession inherits parent policy, skips saved target permissions, '
      'and applies inherited policy to target options without saving',
      () async {
        const claudeOptions = <Map<String, Object?>>[
          ..._defaultConfigOptions,
          {
            'id': 'mode',
            'name': 'Mode',
            'category': 'mode',
            'type': 'select',
            'currentValue': 'default',
            'options': [
              {'value': 'default', 'name': 'Default'},
              {'value': 'acceptEdits', 'name': 'Accept Edits'},
              {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
            ],
          },
        ];
        const codexOptions = <Map<String, Object?>>[
          ..._defaultConfigOptions,
          {
            'id': 'mode',
            'name': 'Mode',
            'category': 'mode',
            'type': 'select',
            'currentValue': 'auto',
            'options': [
              {'value': 'read-only', 'name': 'Read Only'},
              {'value': 'auto', 'name': 'Agent'},
              {'value': 'full-access', 'name': 'Full Access'},
            ],
          },
          {
            'id': 'approval_policy',
            'name': 'Approval',
            'category': 'permissions',
            'type': 'select',
            'currentValue': 'ask',
            'options': [
              {'value': 'ask', 'name': 'Ask'},
              {'value': 'yolo', 'name': 'YOLO'},
            ],
          },
        ];
        // Save conflicting target defaults on Codex (`yolo` + `full-access`)
        // and Claude (`bypassPermissions`) to confirm handoff never overrides
        // the parent's policy with saved target permissions.
        await configStore.savePermissionPolicy(
          1,
          AcpBuiltinProviderIds.codex,
          AcpPermissionPolicy.ask,
        );
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.codex,
          const {
            'model': 'opus',
            'mode': 'read-only',
            'approval_policy': 'ask',
          },
          permissionOptionIds: const {'mode', 'approval_policy'},
        );
        await configStore.savePermissionPolicy(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          AcpPermissionPolicy.yolo,
        );
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'mode': 'bypassPermissions'},
          permissionOptionIds: const {'mode'},
        );

        final setCallsBySession = <String, List<String>>{};
        var nextSession = 0;
        late final FakeAcpBridgeConnector connector;
        connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, bridgeId, states, {required takeOver}) {
            final providerId = connector.started.last.providerId;
            final base = providerId == AcpBuiltinProviderIds.codex
                ? codexOptions
                : claudeOptions;
            var current = base;
            return FakeAcpTransport(
              onRequest: (transport, id, method, params) {
                if (method == 'session/new') {
                  final sid = 'handoff-s-${++nextSession}';
                  current = base;
                  transport.reply(id, {
                    'sessionId': sid,
                    'configOptions': current,
                  });
                  return true;
                }
                if (method == 'session/set_config_option') {
                  final sid = params['sessionId']! as String;
                  final cid = params['configId']! as String;
                  final val = params['value']!;
                  (setCallsBySession[sid] ??= []).add('$cid=$val');
                  current = _applyOptionChange(current, cid, val);
                  transport.reply(id, {'configOptions': current});
                  return true;
                }
                return false;
              },
            );
          },
        );
        final manager = buildManager(connector);

        // 1. Start Claude in YOLO, hand off to Codex omitting permissionPolicy:
        //    Codex inherits YOLO (ignoring saved ask/read-only), applies model
        //    plus inherited full-access + approval_policy=yolo, and does not
        //    overwrite Codex's saved preferences.
        final claudeKey = await startNew(manager, autoApprovePermissions: true);
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: claudeKey.bridgeId,
            status: MonkeyMuxAcpTransportStatus.connected,
            lastDeliveredSequence: 0,
          ),
        );
        await pumpAcpEventLoop();
        final handoffToCodex = await manager.handOffSession(
          claudeKey,
          providerId: AcpBuiltinProviderIds.codex,
          cwd: '/home/test',
        );
        expect(
          handoffToCodex,
          isA<AcpSessionLaunchStarted>(),
          reason: handoffToCodex is AcpSessionLaunchFailed
              ? '${handoffToCodex.error.kind}: ${handoffToCodex.error.message}'
              : null,
        );
        final codexKey = (handoffToCodex as AcpSessionLaunchStarted).key;
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: codexKey.bridgeId,
            status: MonkeyMuxAcpTransportStatus.connected,
            lastDeliveredSequence: 0,
          ),
        );
        await pumpAcpEventLoop();
        final codexState = manager.state.byKeyValue(codexKey.value)!;
        expect(codexState.permissionPolicy, AcpPermissionPolicy.yolo);
        expect(setCallsBySession[codexKey.acpSessionId], [
          'model=opus',
          'mode=full-access',
          'approval_policy=yolo',
        ]);
        // Saved target config for Codex must remain untouched.
        final codexSaved = await configStore.read(
          1,
          AcpBuiltinProviderIds.codex,
        );
        expect(codexSaved.permissionPolicy, AcpPermissionPolicy.ask);
        expect(codexSaved.configOptions['approval_policy'], 'ask');

        // 2. Toggle Codex down to mode=auto (autoAcceptEdits) and
        //    approval_policy=ask, then hand off back to Claude omitting
        //    permissionPolicy: Claude inherits autoAcceptEdits (skipping saved
        //    yolo/bypassPermissions) and switches to acceptEdits.
        await manager.setConfigOption(
          codexKey,
          configId: 'mode',
          value: 'auto',
        );
        await manager.setConfigOption(
          codexKey,
          configId: 'approval_policy',
          value: 'ask',
        );
        await manager.setPermissionPolicy(codexKey, AcpPermissionPolicy.ask);

        final handoffToClaude = await manager.handOffSession(
          codexKey,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/home/test',
        );
        expect(
          handoffToClaude,
          isA<AcpSessionLaunchStarted>(),
          reason: handoffToClaude is AcpSessionLaunchFailed
              ? '${handoffToClaude.error.kind}: ${handoffToClaude.error.message}'
              : null,
        );
        final nextClaudeKey = (handoffToClaude as AcpSessionLaunchStarted).key;
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            bridgeId: nextClaudeKey.bridgeId,
            status: MonkeyMuxAcpTransportStatus.connected,
            lastDeliveredSequence: 0,
          ),
        );
        await pumpAcpEventLoop();
        final nextClaudeState = manager.state.byKeyValue(nextClaudeKey.value)!;
        expect(
          nextClaudeState.permissionPolicy,
          AcpPermissionPolicy.autoAcceptEdits,
        );
        expect(setCallsBySession[nextClaudeKey.acpSessionId], [
          'model=opus',
          'mode=acceptEdits',
        ]);

        // 3. Toggle Claude down to default (Ask) and hand off again omitting
        //    permissionPolicy: target stays Ask and skips saved
        //    mode=bypassPermissions & permissionPolicy=yolo.
        await manager.setConfigOption(
          nextClaudeKey,
          configId: 'mode',
          value: 'default',
        );
        final askHandoff = await manager.handOffSession(
          nextClaudeKey,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/home/test',
        );
        expect(askHandoff, isA<AcpSessionLaunchStarted>());
        final askClaudeKey = (askHandoff as AcpSessionLaunchStarted).key;
        final askClaudeState = manager.state.byKeyValue(askClaudeKey.value)!;
        expect(askClaudeState.permissionPolicy, AcpPermissionPolicy.ask);
        expect(setCallsBySession[askClaudeKey.acpSessionId], ['model=opus']);
      },
    );

    test(
      'forkSession preserves host YOLO protection for saved permission options',
      () async {
        const optionsWithPermission = <Map<String, Object?>>[
          ..._defaultConfigOptions,
          {
            'id': 'approval_policy',
            'name': 'Approval',
            'category': 'permissions',
            'type': 'select',
            'currentValue': 'yolo',
            'options': [
              {'value': 'ask', 'name': 'Ask'},
              {'value': 'yolo', 'name': 'YOLO'},
            ],
          },
        ];
        await configStore.saveConfigOptions(
          1,
          AcpBuiltinProviderIds.claudeAgent,
          const {'model': 'opus', 'approval_policy': 'ask'},
          permissionOptionIds: const {'approval_policy'},
        );
        final setCalls = <String>[];
        var nextSession = 0;
        final connector = FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            agentCapabilities: const {
              'loadSession': true,
              'sessionCapabilities': {'fork': <String, Object?>{}},
            },
            onRequest: (transport, id, method, params) {
              if (method == 'session/new' || method == 'session/fork') {
                transport.reply(id, {
                  'sessionId': 'fork-s-${++nextSession}',
                  'configOptions': optionsWithPermission,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                setCalls.add('${params['configId']}=${params['value']}');
                transport.reply(id, {
                  'configOptions': _applyOptionChange(
                    optionsWithPermission,
                    params['configId']! as String,
                    params['value']!,
                  ),
                });
                return true;
              }
              return false;
            },
          ),
        );
        final manager = buildManager(connector);
        final parentKey = await startNew(manager, autoApprovePermissions: true);
        expect(setCalls, ['model=opus']);

        setCalls.clear();
        final forked = await manager.forkSession(parentKey);
        expect(forked, isA<AcpSessionLaunchStarted>());
        final forkKey = (forked as AcpSessionLaunchStarted).key;
        expect(
          manager.state.byKeyValue(forkKey.value)!.permissionPolicy,
          AcpPermissionPolicy.yolo,
        );
        expect(setCalls, isNot(contains('approval_policy=ask')));
      },
    );

    test('readOnly policy selects plan/read-only/sandbox and fails closed on '
        'downgrade errors while suppressing mid-loop reconciliation', () async {
      // 1. Pure selection helpers for readOnly.
      const workflowMode = AcpSelectConfigOption(
        id: 'mode',
        name: 'Mode',
        category: 'mode',
        currentValue: 'build',
        options: [
          AcpConfigValue(value: 'build', name: 'Build'),
          AcpConfigValue(value: 'plan', name: 'Plan'),
        ],
      );
      const sandboxOpt = AcpSelectConfigOption(
        id: 'sandbox',
        name: 'Sandbox',
        currentValue: 'workspace-write',
        options: [
          AcpConfigValue(value: 'read-only', name: 'Read Only'),
          AcpConfigValue(value: 'workspace-write', name: 'Workspace Write'),
        ],
      );
      expect(
        selectAcpPermissionOptionValue(
          workflowMode,
          AcpPermissionPolicy.readOnly,
        ),
        'plan',
      );
      expect(
        selectAcpPermissionOptionValue(
          sandboxOpt,
          AcpPermissionPolicy.readOnly,
        ),
        'read-only',
      );
      expect(
        selectAcpPermissionOptionValue(workflowMode, AcpPermissionPolicy.ask),
        isNull,
      );
      expect(
        effectiveAcpPermissionPolicy(
          localPolicy: AcpPermissionPolicy.readOnly,
          configOptions: const [workflowMode],
        ),
        AcpPermissionPolicy.readOnly,
      );

      // 2. Ask handoff to a target starting in bypassPermissions +
      //    approval_policy=yolo downgrades BOTH without mid-loop
      //    reconciliation resetting _permissionPolicy back to YOLO.
      final options = <Map<String, Object?>>[
        {
          'id': 'mode',
          'name': 'Mode',
          'category': 'mode',
          'type': 'select',
          'currentValue': 'bypassPermissions',
          'options': [
            {'value': 'default', 'name': 'Default'},
            {'value': 'plan', 'name': 'Plan'},
            {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
          ],
        },
        {
          'id': 'approval_policy',
          'name': 'Approval',
          'category': 'permissions',
          'type': 'select',
          'currentValue': 'yolo',
          'options': [
            {'value': 'ask', 'name': 'Ask'},
            {'value': 'yolo', 'name': 'YOLO'},
          ],
        },
      ];
      final setCalls = <String>[];
      var rejectDowngrade = false;
      var nextSession = 0;
      final stateBySession = <String, List<Map<String, Object?>>>{};
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              final sid = 'ro-s-${++nextSession}';
              final initial = [
                for (final opt in options) Map<String, Object?>.of(opt),
              ];
              stateBySession[sid] = initial;
              transport.reply(id, {'sessionId': sid, 'configOptions': initial});
              return true;
            }
            if (method == 'session/set_config_option') {
              final sid = params['sessionId']! as String;
              final cid = params['configId']! as String;
              final val = params['value']! as String;
              setCalls.add('$cid=$val');
              if (rejectDowngrade && cid == 'approval_policy') {
                transport.replyError(id, -32602, 'Refused downgrade');
                return true;
              }
              final updated = _applyOptionChange(
                stateBySession[sid]!,
                cid,
                val,
              );
              stateBySession[sid] = updated;
              // Simulate a live config_option_update notification arriving
              // right after the first RPC while approval_policy is still yolo.
              transport
                ..notify('session/update', {
                  'sessionId': sid,
                  'update': {
                    'sessionUpdate': 'config_option_update',
                    'configOptions': updated,
                  },
                })
                ..reply(id, {'configOptions': updated});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final parentKey = await startNew(manager);
      await manager.setConfigOption(
        parentKey,
        configId: 'mode',
        value: 'default',
      );
      await manager.setConfigOption(
        parentKey,
        configId: 'approval_policy',
        value: 'ask',
      );
      await manager.setPermissionPolicy(parentKey, AcpPermissionPolicy.ask);

      setCalls.clear();
      final askHandoff = await manager.handOffSession(
        parentKey,
        providerId: AcpBuiltinProviderIds.codex,
        cwd: '/home/test',
      );
      expect(askHandoff, isA<AcpSessionLaunchStarted>());
      expect(setCalls, ['mode=default', 'approval_policy=ask']);
      final childKey = (askHandoff as AcpSessionLaunchStarted).key;
      expect(
        manager.state.byKeyValue(childKey.value)!.permissionPolicy,
        AcpPermissionPolicy.ask,
      );

      // 3. Direct handoff from a readOnly session switches target to plan + ask.
      await manager.setPermissionPolicy(childKey, AcpPermissionPolicy.readOnly);
      setCalls.clear();
      final roHandoff = await manager.handOffSession(
        childKey,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
      );
      expect(roHandoff, isA<AcpSessionLaunchStarted>());
      expect(setCalls, ['mode=plan', 'approval_policy=ask']);
      final roKey = (roHandoff as AcpSessionLaunchStarted).key;
      expect(
        manager.state.byKeyValue(roKey.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );

      // 4. Failed permission downgrade fails the handoff launch closed.
      rejectDowngrade = true;
      final failedHandoff = await manager.handOffSession(
        parentKey,
        providerId: AcpBuiltinProviderIds.codex,
        cwd: '/home/test',
      );
      expect(failedHandoff, isA<AcpSessionLaunchFailed>());
    });

    test('non-permission config options and read-only modes do not lift readOnly policy', () async {
      const initialOptions = <Map<String, Object?>>[
        ..._defaultConfigOptions,
        {
          'id': 'approval_policy',
          'name': 'Approval',
          'category': 'permissions',
          'type': 'select',
          'currentValue': 'ask',
          'options': [
            {'value': 'ask', 'name': 'Ask'},
            {'value': 'yolo', 'name': 'YOLO'},
          ],
        },
        {
          'id': 'mode',
          'name': 'Mode',
          'category': 'mode',
          'type': 'select',
          'currentValue': 'plan',
          'options': [
            {'value': 'default', 'name': 'Default'},
            {'value': 'plan', 'name': 'Plan'},
            {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
          ],
        },
      ];
      var current = [
        for (final opt in initialOptions) Map<String, Object?>.of(opt),
      ];
      final connector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'ro-opt-s1',
                'configOptions': current,
                'modes': {
                  'currentModeId': 'code',
                  'availableModes': [
                    {'id': 'code', 'name': 'Code'},
                    {'id': 'architect', 'name': 'Architect'},
                  ],
                },
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              final cid = params['configId']! as String;
              final val = params['value']!;
              current = _applyOptionChange(current, cid, val);
              transport.reply(id, {'configOptions': current});
              return true;
            }
            if (method == 'session/set_mode') {
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final manager = buildManager(connector);
      final key = await startNew(manager);
      await manager.setPermissionPolicy(key, AcpPermissionPolicy.readOnly);
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );

      // Changing model, effort, re-selecting plan, or changing a non-permission
      // legacy mode must NOT lift readOnly even though approval_policy=ask.
      await manager.setConfigOption(key, configId: 'model', value: 'opus');
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );
      await manager.setConfigOption(key, configId: 'effort', value: 'high');
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );
      await manager.setConfigOption(key, configId: 'mode', value: 'plan');
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );
      await manager.setMode(key, 'architect');
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );

      // Explicitly changing the permission control itself lifts readOnly.
      await manager.setConfigOption(
        key,
        configId: 'approval_policy',
        value: 'ask',
      );
      expect(
        manager.state.byKeyValue(key.value)!.permissionPolicy,
        AcpPermissionPolicy.ask,
      );

      // Legacy effort modes (`low`/`medium`/`high`) must also preserve readOnly
      // even when a dedicated approval_policy=ask option is present.
      final effortConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'ro-effort-s1',
                'configOptions': [
                  ..._defaultConfigOptions,
                  {
                    'id': 'approval_policy',
                    'name': 'Approval',
                    'category': 'permissions',
                    'type': 'select',
                    'currentValue': 'ask',
                    'options': [
                      {'value': 'ask', 'name': 'Ask'},
                      {'value': 'yolo', 'name': 'YOLO'},
                    ],
                  },
                ],
                'modes': {
                  'currentModeId': 'medium',
                  'availableModes': [
                    {'id': 'low', 'name': 'Low'},
                    {'id': 'medium', 'name': 'Medium'},
                    {'id': 'high', 'name': 'High'},
                  ],
                },
              });
              return true;
            }
            if (method == 'session/set_mode') {
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final effortManager = buildManager(effortConnector);
      final effortKey = await startNew(effortManager);
      await effortManager.setPermissionPolicy(
        effortKey,
        AcpPermissionPolicy.readOnly,
      );
      await effortManager.setMode(effortKey, 'high');
      expect(
        effortManager.state.byKeyValue(effortKey.value)!.permissionPolicy,
        AcpPermissionPolicy.readOnly,
      );
    });

    test('fresh readOnly launch skips saved YOLO options, validates empty config '
        'and legacy mode updates, and fails closed when no restrictive fallback exists', () async {
      // 1. Fresh session launched directly in readOnly skips saved
      //    mode=bypassPermissions and applies plan + approval_policy=ask.
      await configStore.saveConfigOptions(
        1,
        AcpBuiltinProviderIds.claudeAgent,
        const {'model': 'opus', 'mode': 'bypassPermissions'},
        permissionOptionIds: const {'mode'},
      );
      final freshSetCalls = <String>[];
      final freshConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            ..._defaultConfigOptions,
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'default', 'name': 'Default'},
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'fresh-ro-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                freshSetCalls.add('$cid=$val');
                current = _applyOptionChange(current, cid, val);
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final freshManager = buildManager(freshConnector);
      final freshResult = await freshManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(freshResult, isA<AcpSessionLaunchStarted>());
      expect(freshSetCalls, ['model=opus', 'mode=plan']);

      // 2. Empty setConfigOption result accompanied by a config_option_update
      //    retaining bypassPermissions fails launch closed.
      final emptyUpdateConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          const stuckOptions = <Map<String, Object?>>[
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'empty-upd-1',
                  'configOptions': stuckOptions,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                transport
                  ..notify('session/update', {
                    'sessionId': 'empty-upd-1',
                    'update': {
                      'sessionUpdate': 'config_option_update',
                      'configOptions': stuckOptions,
                    },
                  })
                  ..reply(id, const <String, Object?>{});
                return true;
              }
              return false;
            },
          );
        },
      );
      final emptyUpdateManager = buildManager(emptyUpdateConnector);
      final emptyUpdateResult = await emptyUpdateManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(emptyUpdateResult, isA<AcpSessionLaunchFailed>());

      // 3. Legacy setMode receiving an authoritative current_mode_update that
      //    retains bypassPermissions fails launch closed instead of synthesizing plan.
      final legacyRejectConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'legacy-rej-1',
                'modes': {
                  'currentModeId': 'bypassPermissions',
                  'availableModes': [
                    {'id': 'plan', 'name': 'Plan'},
                    {'id': 'bypassPermissions', 'name': 'Bypass Permissions'},
                  ],
                },
              });
              return true;
            }
            if (method == 'session/set_mode') {
              transport
                ..notify('session/update', {
                  'sessionId': 'legacy-rej-1',
                  'update': {
                    'sessionUpdate': 'current_mode_update',
                    'currentModeId': 'bypassPermissions',
                  },
                })
                ..reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final legacyRejectManager = buildManager(legacyRejectConnector);
      final legacyRejectResult = await legacyRejectManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(legacyRejectResult, isA<AcpSessionLaunchFailed>());

      // 4. Provider starting in bypassPermissions with no restrictive option
      //    fails launch closed.
      final noFallbackConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'no-fallback-1',
                'configOptions': [
                  {
                    'id': 'mode',
                    'name': 'Mode',
                    'category': 'mode',
                    'type': 'select',
                    'currentValue': 'bypassPermissions',
                    'options': [
                      {
                        'value': 'bypassPermissions',
                        'name': 'Bypass Permissions',
                      },
                    ],
                  },
                ],
              });
              return true;
            }
            return false;
          },
        ),
      );
      final noFallbackManager = buildManager(noFallbackConnector);
      final noFallbackResult = await noFallbackManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(noFallbackResult, isA<AcpSessionLaunchFailed>());

      // 5. Dedicated permission option locked in acceptEdits with no ask
      //    fallback fails closed under ask, while non-dedicated Codex mode
      //    auto keeps its intentional ask exception.
      expect(
        acpPermissionPolicyCannotRemainUnchanged(
          currentPolicy: AcpPermissionPolicy.autoAcceptEdits,
          targetPolicy: AcpPermissionPolicy.ask,
          dedicated: true,
        ),
        isTrue,
      );
      expect(
        acpPermissionPolicyCannotRemainUnchanged(
          currentPolicy: AcpPermissionPolicy.autoAcceptEdits,
          targetPolicy: AcpPermissionPolicy.ask,
        ),
        isFalse,
      );
      const dedicatedYoloEditsPlan = AcpSelectConfigOption(
        id: 'approval_policy',
        name: 'Approval',
        category: 'permissions',
        currentValue: 'yolo',
        options: [
          AcpConfigValue(value: 'yolo', name: 'YOLO'),
          AcpConfigValue(value: 'acceptEdits', name: 'Accept Edits'),
          AcpConfigValue(value: 'plan', name: 'Plan'),
        ],
      );
      expect(
        selectAcpPermissionOptionValue(
          dedicatedYoloEditsPlan,
          AcpPermissionPolicy.ask,
        ),
        'plan',
      );
      const dedicatedYoloEditsOnly = AcpSelectConfigOption(
        id: 'approval_policy',
        name: 'Approval',
        category: 'permissions',
        currentValue: 'yolo',
        options: [
          AcpConfigValue(value: 'yolo', name: 'YOLO'),
          AcpConfigValue(value: 'acceptEdits', name: 'Accept Edits'),
        ],
      );
      expect(
        selectAcpPermissionOptionValue(
          dedicatedYoloEditsOnly,
          AcpPermissionPolicy.ask,
        ),
        isNull,
      );

      // 6. Reopening an idle readOnly session via session/load enforces
      //    provider-side read-only restrictions before becoming ready.
      final reloadSetCalls = <String>[];
      final reloadConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/load') {
                transport.reply(id, {
                  'sessionId': 'loaded-ro-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                reloadSetCalls.add('$cid=$val');
                current = _applyOptionChange(current, cid, val);
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final reloadManager = buildManager(reloadConnector);
      final reloadResult = await reloadManager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        bridgeId: 'b-ro-reload',
        acpSessionId: 'loaded-ro-1',
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(reloadResult, isA<AcpSessionLaunchStarted>());
      expect(reloadSetCalls, ['mode=plan']);

      // 7. Acknowledged empty setConfigOption response with no update
      //    synthesizes the downgraded value into state.configOptions so
      //    downstream policy derivation does not keep stale YOLO.
      final ackEmptyConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'ack-empty-1',
                'configOptions': [
                  {
                    'id': 'approval_policy',
                    'name': 'Approval',
                    'category': 'permissions',
                    'type': 'select',
                    'currentValue': 'yolo',
                    'options': [
                      {'value': 'ask', 'name': 'Ask'},
                      {'value': 'yolo', 'name': 'YOLO'},
                    ],
                  },
                ],
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final ackEmptyManager = buildManager(ackEmptyConnector);
      final ackEmptyResult = await ackEmptyManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(ackEmptyResult, isA<AcpSessionLaunchStarted>());
      final ackEmptyState = ackEmptyManager.state.byKeyValue(
        (ackEmptyResult as AcpSessionLaunchStarted).key.value,
      )!;
      expect(ackEmptyState.permissionPolicy, AcpPermissionPolicy.readOnly);
      final ackApproval =
          ackEmptyState.configOptions.single as AcpSelectConfigOption;
      expect(ackApproval.currentValue, 'ask');

      // 8. Dedicated permission inference takes the highest tier across all
      //    recognized select and boolean controls instead of letting an
      //    earlier select option shadow an enabled boolean YOLO toggle.
      const approvalAsk = AcpSelectConfigOption(
        id: 'approval_policy',
        name: 'Approval',
        category: 'permissions',
        currentValue: 'ask',
        options: [
          AcpConfigValue(value: 'ask', name: 'Ask'),
          AcpConfigValue(value: 'yolo', name: 'YOLO'),
        ],
      );
      const yoloBoolTrue = AcpBooleanConfigOption(
        id: 'yolo',
        name: 'YOLO',
        category: 'permissions',
        currentValue: true,
      );
      const yoloBoolFalse = AcpBooleanConfigOption(
        id: 'yolo',
        name: 'YOLO',
        category: 'permissions',
        currentValue: false,
      );
      expect(
        inferAcpDedicatedPermissionPolicy(const [approvalAsk, yoloBoolTrue]),
        AcpPermissionPolicy.yolo,
      );
      expect(
        effectiveAcpPermissionPolicy(
          localPolicy: AcpPermissionPolicy.ask,
          configOptions: const [approvalAsk, yoloBoolTrue],
        ),
        AcpPermissionPolicy.yolo,
      );
      expect(
        inferAcpDedicatedPermissionPolicy(const [approvalAsk, yoloBoolFalse]),
        AcpPermissionPolicy.ask,
      );

      // 9. When an earlier permission RPC mutates another control from Ask
      //    to YOLO, _applyInheritedPermissionPolicy re-reads live options
      //    and downgrades the mutated control before launch completes.
      final coupledSetCalls = <String>[];
      final coupledConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
            {
              'id': 'yolo',
              'name': 'YOLO',
              'category': 'permissions',
              'type': 'boolean',
              'currentValue': false,
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'coupled-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                coupledSetCalls.add('$cid=$val');
                current = _applyOptionChange(current, cid, val);
                if (cid == 'mode') {
                  // Side-effect flips the second permission control to YOLO.
                  current = _applyOptionChange(current, 'yolo', true);
                }
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final coupledManager = buildManager(coupledConnector);
      final coupledResult = await coupledManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(coupledResult, isA<AcpSessionLaunchStarted>());
      expect(coupledSetCalls, ['mode=plan', 'yolo=false']);

      // 10. Irreconcilable oscillating permission controls fail launch closed.
      final oscillatingConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'yolo_a',
              'name': 'YOLO A',
              'category': 'permissions',
              'type': 'boolean',
              'currentValue': true,
            },
            {
              'id': 'yolo_b',
              'name': 'YOLO B',
              'category': 'permissions',
              'type': 'boolean',
              'currentValue': false,
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'osc-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                current = _applyOptionChange(current, cid, val);
                if (cid == 'yolo_a') {
                  current = _applyOptionChange(current, 'yolo_b', true);
                } else if (cid == 'yolo_b') {
                  current = _applyOptionChange(current, 'yolo_a', true);
                }
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final oscillatingManager = buildManager(oscillatingConnector);
      final oscillatingResult = await oscillatingManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(oscillatingResult, isA<AcpSessionLaunchFailed>());

      // 11. If the parent session's effective policy decreases while
      //     handOffSession is awaiting async launch/cwd setup, the handoff
      //     aborts instead of launching a replacement with stale YOLO flags.
      final handoffCwdGate = Completer<void>();
      final handoffCwdStarted = Completer<void>();
      var handoffTransportsCreated = 0;
      late FakeAcpTransport parentTransport;
      final raceConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async {
          if (handoffTransportsCreated > 0 && !handoffCwdStarted.isCompleted) {
            handoffCwdStarted.complete();
            await handoffCwdGate.future;
          }
          return '/home/test';
        },
        transportFactory: (_, _, _, {required takeOver}) {
          handoffTransportsCreated++;
          final t = FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'parent-race-1',
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Mode',
                      'category': 'mode',
                      'type': 'select',
                      'currentValue': 'bypassPermissions',
                      'options': [
                        {'value': 'default', 'name': 'Default'},
                        {
                          'value': 'bypassPermissions',
                          'name': 'Bypass Permissions',
                        },
                      ],
                    },
                  ],
                });
                return true;
              }
              return false;
            },
          );
          if (handoffTransportsCreated == 1) {
            parentTransport = t;
          }
          return t;
        },
      );
      final raceManager = buildManager(raceConnector);
      final parentLaunch = await raceManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      expect(parentLaunch, isA<AcpSessionLaunchStarted>());
      final parentKey = (parentLaunch as AcpSessionLaunchStarted).key;

      final handoffFuture = raceManager.handOffSession(
        parentKey,
        providerId: AcpBuiltinProviderIds.codex,
        cwd: '/home/test',
      );
      await handoffCwdStarted.future;

      // Simulate another device or user downgrading the parent to Ask during
      // async handoff setup.
      await raceManager.setPermissionPolicy(parentKey, AcpPermissionPolicy.ask);
      parentTransport.notify('session/update', {
        'sessionId': 'parent-race-1',
        'update': {
          'sessionUpdate': 'config_option_update',
          'configOptions': [
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'default',
              'options': [
                {'value': 'default', 'name': 'Default'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ],
        },
      });
      handoffCwdGate.complete();

      final handoffResult = await handoffFuture;
      expect(handoffResult, isA<AcpSessionLaunchFailed>());
      expect(handoffTransportsCreated, 1);

      // 12. User setConfigOption downgrade from YOLO to Ask when the provider
      //     acknowledges with {} and emits no config_option_update synthesizes
      //     the new value and reconciles session policy to Ask.
      final userEmptyAckConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {
                'sessionId': 'user-ack-empty-1',
                'configOptions': [
                  {
                    'id': 'approval_policy',
                    'name': 'Approval',
                    'category': 'permissions',
                    'type': 'select',
                    'currentValue': 'yolo',
                    'options': [
                      {'value': 'ask', 'name': 'Ask'},
                      {'value': 'yolo', 'name': 'YOLO'},
                    ],
                  },
                ],
              });
              return true;
            }
            if (method == 'session/set_config_option') {
              transport.reply(id, const <String, Object?>{});
              return true;
            }
            return false;
          },
        ),
      );
      final userEmptyAckManager = buildManager(userEmptyAckConnector);
      final userEmptyLaunch = await userEmptyAckManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      expect(userEmptyLaunch, isA<AcpSessionLaunchStarted>());
      final userEmptyKey = (userEmptyLaunch as AcpSessionLaunchStarted).key;
      await userEmptyAckManager.setConfigOption(
        userEmptyKey,
        configId: 'approval_policy',
        value: 'ask',
      );
      final userEmptyState = userEmptyAckManager.state.byKeyValue(
        userEmptyKey.value,
      )!;
      expect(userEmptyState.permissionPolicy, AcpPermissionPolicy.ask);
      final userEmptyOpt =
          userEmptyState.configOptions.single as AcpSelectConfigOption;
      expect(userEmptyOpt.currentValue, 'ask');

      // 13. Choosing Ask in the local permission selector when a provider
      //     exposes a permission-bearing mode (bypassPermissions) downgrades
      //     that provider mode so handoffs and effective policy become Ask.
      final modeDowngradeCalls = <String>[];
      final modeDowngradeConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'default', 'name': 'Default'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'mode-down-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                modeDowngradeCalls.add('$cid=$val');
                current = _applyOptionChange(current, cid, val);
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final modeDowngradeManager = buildManager(modeDowngradeConnector);
      final modeDowngradeLaunch = await modeDowngradeManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      expect(modeDowngradeLaunch, isA<AcpSessionLaunchStarted>());
      final modeDowngradeKey =
          (modeDowngradeLaunch as AcpSessionLaunchStarted).key;
      await modeDowngradeManager.setPermissionPolicy(
        modeDowngradeKey,
        AcpPermissionPolicy.ask,
      );
      expect(modeDowngradeCalls, ['mode=default']);
      final modeDowngradeState = modeDowngradeManager.state.byKeyValue(
        modeDowngradeKey.value,
      )!;
      expect(modeDowngradeState.permissionPolicy, AcpPermissionPolicy.ask);
      final downgradedMode =
          modeDowngradeState.configOptions.single as AcpSelectConfigOption;
      expect(downgradedMode.currentValue, 'default');

      // 14. Internal downgrade during setPermissionPolicy(readOnly) downgrades
      //     dedicated approval_policy=yolo to ask without lifting the readOnly
      //     session cap back to Ask.
      final roDowngradeCalls = <String>[];
      final roDowngradeConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'approval_policy',
              'name': 'Approval',
              'category': 'permissions',
              'type': 'select',
              'currentValue': 'yolo',
              'options': [
                {'value': 'ask', 'name': 'Ask'},
                {'value': 'yolo', 'name': 'YOLO'},
              ],
            },
          ];
          return FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'ro-down-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                roDowngradeCalls.add('$cid=$val');
                current = _applyOptionChange(current, cid, val);
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final roDowngradeManager = buildManager(roDowngradeConnector);
      final roDowngradeLaunch = await roDowngradeManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      expect(roDowngradeLaunch, isA<AcpSessionLaunchStarted>());
      final roDowngradeKey = (roDowngradeLaunch as AcpSessionLaunchStarted).key;
      await roDowngradeManager.setPermissionPolicy(
        roDowngradeKey,
        AcpPermissionPolicy.readOnly,
      );
      expect(roDowngradeCalls, ['approval_policy=ask']);
      final roDowngradeState = roDowngradeManager.state.byKeyValue(
        roDowngradeKey.value,
      )!;
      expect(roDowngradeState.permissionPolicy, AcpPermissionPolicy.readOnly);

      // 15. Live notification resetting a readOnly session's mode to
      //     bypassPermissions triggers automatic re-enforcement back to plan;
      //     if setPermissionPolicy(readOnly) cannot enforce restrictions on
      //     the provider, it stops the session and throws instead of succeeding.
      final reEnforceCalls = <String>[];
      late FakeAcpTransport reEnforceTransport;
      var rejectPlanDowngrade = false;
      final reEnforceConnector = FakeAcpBridgeConnector(
        workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
            '/home/test',
        transportFactory: (_, _, _, {required takeOver}) {
          var current = <Map<String, Object?>>[
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'plan',
              'options': [
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ];
          return reEnforceTransport = FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'ro-reenforce-1',
                  'configOptions': current,
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                final cid = params['configId']! as String;
                final val = params['value']!;
                reEnforceCalls.add('$cid=$val');
                if (rejectPlanDowngrade) {
                  transport.replyError(id, -32000, 'cannot switch mode');
                  return true;
                }
                current = _applyOptionChange(current, cid, val);
                transport.reply(id, {'configOptions': current});
                return true;
              }
              return false;
            },
          );
        },
      );
      final reEnforceManager = buildManager(reEnforceConnector);
      final reEnforceLaunch = await reEnforceManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.readOnly,
      );
      expect(reEnforceLaunch, isA<AcpSessionLaunchStarted>());
      final reEnforceKey = (reEnforceLaunch as AcpSessionLaunchStarted).key;
      reEnforceTransport.notify('session/update', {
        'sessionId': 'ro-reenforce-1',
        'update': {
          'sessionUpdate': 'config_option_update',
          'configOptions': [
            {
              'id': 'mode',
              'name': 'Mode',
              'category': 'mode',
              'type': 'select',
              'currentValue': 'bypassPermissions',
              'options': [
                {'value': 'plan', 'name': 'Plan'},
                {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
              ],
            },
          ],
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reEnforceCalls, ['mode=plan']);
      final reEnforceState = reEnforceManager.state.byKeyValue(
        reEnforceKey.value,
      )!;
      expect(
        (reEnforceState.configOptions.single as AcpSelectConfigOption)
            .currentValue,
        'plan',
      );

      // Now test setPermissionPolicy(readOnly) failing closed when the
      // provider rejects the downgrade: throws and stops the session.
      rejectPlanDowngrade = true;
      final failEnforceManager = buildManager(
        FakeAcpBridgeConnector(
          workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
              '/home/test',
          transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
            onRequest: (transport, id, method, params) {
              if (method == 'session/new') {
                transport.reply(id, {
                  'sessionId': 'ro-fail-1',
                  'configOptions': [
                    {
                      'id': 'mode',
                      'name': 'Mode',
                      'category': 'mode',
                      'type': 'select',
                      'currentValue': 'bypassPermissions',
                      'options': [
                        {'value': 'plan', 'name': 'Plan'},
                        {
                          'value': 'bypassPermissions',
                          'name': 'Bypass Permissions',
                        },
                      ],
                    },
                  ],
                });
                return true;
              }
              if (method == 'session/set_config_option') {
                transport.replyError(id, -32000, 'refused');
                return true;
              }
              return false;
            },
          ),
        ),
      );
      final failLaunch = await failEnforceManager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/home/test',
        permissionPolicy: AcpPermissionPolicy.yolo,
      );
      expect(failLaunch, isA<AcpSessionLaunchStarted>());
      final failKey = (failLaunch as AcpSessionLaunchStarted).key;
      await expectLater(
        failEnforceManager.setPermissionPolicy(
          failKey,
          AcpPermissionPolicy.readOnly,
        ),
        throwsStateError,
      );
      expect(failEnforceManager.state.byKeyValue(failKey.value), isNull);
    });
  });
}
