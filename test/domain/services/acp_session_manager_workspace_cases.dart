// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client_capability_service.dart';
import 'package:monkeyssh/domain/services/acp_mcp_server_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_workspace_instructions_store.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

class _MemoryFileSystem implements AcpRemoteFileSystem {
  final files = <String, String>{};
  final missing = <String>{};

  @override
  Future<String> canonicalizeExistingPath(String path) async {
    if (missing.contains(path)) throw const AcpClientCapabilityException('x');
    return path;
  }

  @override
  Future<String> canonicalizeWritePath(String path) async => path;

  @override
  Future<Uint8List> read(String path, {required int maxBytes}) async {
    final content = files[path];
    if (content == null) {
      throw const AcpClientCapabilityException('Missing file');
    }
    return Uint8List.fromList(utf8.encode(content));
  }

  @override
  Future<void> write(String path, Uint8List bytes) async {}
}

class _NoTerminals implements AcpTerminalExecutor {
  String? lastCommand;
  @override
  Future<AcpTerminalProcess> start(String command) {
    lastCommand = command;
    throw UnimplementedError();
  }
}

class _Connector extends FakeAcpBridgeConnector {
  _Connector({
    bool http = false,
    bool systemPrompt = false,
    bool systemPromptOverride = false,
    bool announceDuringSetup = false,
    void Function(FakeAcpTransport, Object)? onLoad,
    bool additionalDirectories = true,
    super.capabilityBinding,
  }) : super(
         transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
           onRequest: (transport, id, method, _) {
             if (method == 'session/load' && onLoad != null) {
               onLoad(transport, id);
               return true;
             }
             if (!announceDuringSetup || method != 'session/new') return false;
             transport
               ..reply(id, {'sessionId': 'root'})
               ..notify('session/update', {
                 'sessionId': 'root',
                 'update': {
                   'sessionUpdate': 'subagent_update',
                   'sessionId': 'child',
                   'title': 'Scout',
                   'cwd': '/repo/work',
                 },
               })
               ..notify('session/update', {
                 'sessionId': 'child',
                 'update': {
                   'sessionUpdate': 'agent_message_chunk',
                   'content': {'type': 'text', 'text': 'Ready'},
                 },
               })
               ..request('earlier-terminal', 'terminal/create', {
                 'sessionId': 'child',
                 'command': 'whoami',
               })
               ..notify('session/update', {
                 'sessionId': 'root',
                 'update': {
                   'sessionUpdate': 'subagent_update',
                   'sessionId': 'child',
                   'state': {'state': 'idle', 'stopReason': 'cancelled'},
                 },
               })
               ..sendServerRequest('terminal/create', {
                 'sessionId': 'child',
                 'command': 'pwd',
               });
             return true;
           },
           agentCapabilities: <String, Object?>{
             'loadSession': true,
             'mcpCapabilities': <String, Object?>{'http': http, 'sse': false},
             'sessionCapabilities': <String, Object?>{
               if (systemPrompt || systemPromptOverride)
                 'systemPrompt': systemPromptOverride
                     ? <String, Object?>{
                         'mode': <String, Object?>{
                           'override': <String, Object?>{},
                         },
                       }
                     : <String, Object?>{},
               'resume': <String, Object?>{},
               'fork': <String, Object?>{},
               if (additionalDirectories)
                 'additionalDirectories': <String, Object?>{},
             },
           },
         ),
       );

  Set<String> get bridges => availableBridges;
  final Set<String> unresolvable = {};

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async {
    if (unresolvable.contains(cwd)) throw const AcpWorkingDirectoryException();
    if (cwd == '~') return '/home/test';
    if (cwd.startsWith('~/')) return '/home/test/${cwd.substring(2)}';
    return cwd.startsWith('/') ? cwd : '/home/test/$cwd';
  }
}

Future<void> _pump() => pumpAcpEventLoop();

final _stdio = AcpMcpServerConfig(
  id: 'mcp-stdio',
  name: 'filesystem',
  transport: AcpMcpServerTransport.stdio,
  command: '/usr/local/bin/mcp-fs',
  args: const ['--stdio'],
  env: const [AcpMcpNameValue(name: 'TOKEN', value: 'secret')],
  useByDefault: true,
);

final _http = AcpMcpServerConfig(
  id: 'mcp-http',
  name: 'github',
  transport: AcpMcpServerTransport.http,
  url: 'https://mcp.example.com/mcp',
  headers: const [AcpMcpNameValue(name: 'Authorization', value: 'Bearer t')],
  useByDefault: true,
);

final _sse = AcpMcpServerConfig(
  id: 'mcp-sse',
  name: 'events',
  transport: AcpMcpServerTransport.sse,
  url: 'https://events.example.com/sse',
);

/// Registers tests from acp_session_manager_workspace_test.dart.
void registerDomainServicesAcpSessionManagerWorkspaceTests() {
  group('acp_session_manager_workspace', () {
    late AppDatabase database;
    late SettingsService settings;
    late AcpRecentSessionsService recents;
    late AcpMcpServerService mcpServers;
    late AcpWorkspaceInstructionsStore instructions;

    AcpSessionManager build(_Connector connector) {
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recents,
        workspaceInstructions: instructions,
        mcpServerService: mcpServers,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(manager.dispose);
      return manager;
    }

    setUp(() async {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(database);
      recents = AcpRecentSessionsService(settings);
      instructions = AcpWorkspaceInstructionsStore(
        settings,
        SecretEncryptionService.forTesting(),
      );
      mcpServers = AcpMcpServerService(
        settings,
        SecretEncryptionService.forTesting(),
      );
      for (final server in [_stdio, _http, _sse]) {
        await mcpServers.saveServer(server);
      }
    });

    tearDown(() async {
      await database.close();
    });

    Future<AcpSessionKey> start(
      AcpSessionManager manager, {
      AcpSessionWorkspaceOptions? workspace,
    }) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
        workspace: workspace,
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    test(
      'setup preserves child workspace and cancels only earlier requests',
      () async {
        final terminals = _NoTerminals();
        final connector = _Connector(
          announceDuringSetup: true,
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: _MemoryFileSystem(),
            terminalExecutor: terminals,
          ),
        );
        final manager = build(connector);
        final key = await start(manager);
        await _pump();
        final wire = connector.transports[key.bridgeId]!;
        expect(
          wire.responses['earlier-terminal']?['error'],
          containsPair('code', -32800),
        );
        expect(terminals.lastCommand, contains('/repo/work'));
        final published = await manager.states.firstWhere(
          (snapshot) =>
              snapshot.byKeyValue(key.value)!.timeline.entries.isNotEmpty,
        );
        expect(published.byKeyValue(key.value)!.timeline.entries, hasLength(2));
      },
    );

    test(
      'a child workspace narrows file access and inherits later parent patches',
      () async {
        final fs = _MemoryFileSystem()
          ..files.addAll({
            '/repo/work/a': 'a',
            '/repo/b': 'b',
            '/outside/c': 'c',
          });
        final connector = _Connector(
          capabilityBinding: AcpHostCapabilityBinding(
            fileSystem: fs,
            terminalExecutor: _NoTerminals(),
          ),
        );
        final manager = build(connector);
        final key = await start(manager);
        final wire = connector.transports[key.bridgeId]!;
        void announce(
          String parent,
          String child,
          Map<String, Object?> patch,
        ) => wire.notify('session/update', {
          'sessionId': parent,
          'update': {
            'sessionUpdate': 'subagent_update',
            'sessionId': child,
            ...patch,
          },
        });
        Future<bool> canRead(String path) async {
          final id = wire.sendServerRequest('fs/read_text_file', {
            'sessionId': 'nested',
            'path': path,
          });
          await _pump();
          return wire.responses[id]!.containsKey('result');
        }

        announce(key.acpSessionId, 'child', {
          'cwd': '/repo/work',
          'additionalDirectories': ['/outside'],
        });
        announce('child', 'nested', {});
        expect(await canRead('/repo/work/a'), isTrue);
        expect(manager.childWorkingDirectory(key, 'nested'), '/repo/work');
        expect(await canRead('/repo/b'), isFalse);
        expect(await canRead('/outside/c'), isFalse);
        announce(key.acpSessionId, 'child', {'cwd': null});
        expect(await canRead('/repo/b'), isTrue);
        expect(manager.childWorkingDirectory(key, 'nested'), '/repo');
        announce(key.acpSessionId, 'child', {
          'cwd': '/${'é' * 5000}',
          'additionalDirectories': null,
        });
        expect(await canRead('/repo/b'), isFalse);
        announce(key.acpSessionId, 'child', {
          'cwd': '/repo/work',
          'additionalDirectories': [
            '/repo',
            for (var i = 0; i < 5; i++) '/${'a' * 7000}',
          ],
        });
        expect(await canRead('/repo/b'), isFalse);
      },
    );

    test(
      'activity labels and states survive transcript eviction until completion',
      () async {
        final connector = _Connector();
        final manager = build(connector);
        final key = await start(manager);
        final transport = connector.transports[key.bridgeId]!;
        void update(String owner, Map<String, Object?> value) => transport
            .notify('session/update', {'sessionId': owner, 'update': value});
        AcpSessionState state() => manager.state.byKeyValue(key.value)!;
        void child(Map<String, Object?> fields) => update(key.acpSessionId, {
          'sessionUpdate': 'subagent_update',
          'sessionId': 'child',
          ...fields,
        });
        void tool(String kind, Map<String, Object?> fields) => update('child', {
          'sessionUpdate': kind,
          'toolCallId': 'monitor',
          ...fields,
        });
        child({
          'title': 'Scout',
          'state': {'state': 'running'},
        });
        tool('tool_call', {'status': 'in_progress', 'title': 'Watcher'});
        child({'title': 'Reconnect review'});
        tool('tool_call_update', {'title': 'Watch CI'});
        final count = const AcpTimelineLimits().maxEntries;
        for (var i = 0; i < count; i++) {
          update(key.acpSessionId, {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'done-$i',
            'status': 'completed',
          });
        }
        await manager.states.firstWhere((snapshot) {
          final last = snapshot
              .byKeyValue(key.value)!
              .timeline
              .entries
              .lastOrNull;
          return last is AcpToolCallEntry &&
              last.toolCallId == 'done-${count - 1}';
        });
        expect(state().timeline.overflowed, isTrue);
        expect(
          state().timeline.entries.whereType<AcpActivityRecord>(),
          isEmpty,
        );
        final toolId = acpScopedToolId('child', 'monitor');
        expect(
          state().timeline.entries.whereType<AcpToolCallEntry>().any(
            (row) => row.toolCallId == toolId,
          ),
          isFalse,
        );
        final liveTool = state().liveTools[toolId];
        expect(liveTool?.startedAt, isNotNull);
        expect(
          liveTool,
          AcpLiveTool(
            sessionId: 'child',
            title: 'Watch CI',
            status: 'in_progress',
            startedAt: liveTool?.startedAt,
          ),
        );
        expect(state().childStates['child'], (
          title: 'Reconnect review',
          description: null,
          status: 'running',
          canCancel: false,
          stopping: false,
        ));
        child({
          'state': {'state': 'idle'},
        });
        tool('tool_call_update', {'status': 'completed'});
        await _pump();
        expect(state().liveTools, isEmpty);
        expect(state().childStates['child']?.status, 'idle');
      },
    );

    test('announced children keep their own approvals and live notices stay ephemeral', () async {
      final connector = _Connector(
        capabilityBinding: AcpHostCapabilityBinding(
          fileSystem: _MemoryFileSystem(),
          terminalExecutor: _NoTerminals(),
        ),
      );
      final manager = build(connector);
      final key = await start(manager);
      final transport = connector.transports[key.bridgeId]!;
      void update(String id, Map<String, Object?> payload) => transport.notify(
        'session/update',
        {'sessionId': id, 'update': payload},
      );
      AcpSessionState state() => manager.state.byKeyValue(key.value)!;
      update(key.acpSessionId, {
        'sessionUpdate': 'subagent_update',
        'sessionId': 'child',
        'title': 'Scout',
      });
      update(key.acpSessionId, {
        'sessionUpdate': 'notice',
        'severity': 'warning',
        'title': 'Quota running low',
      });
      transport.requestPermission('child', id: 'approval');
      await _pump();
      final permission = state().pendingPermissions.single;
      expect(permission.sessionId, 'child');
      expect(state().notices.firstOrNull?.title, 'Quota running low');
      final notice = state().notices.first;
      update(key.acpSessionId, {
        'sessionUpdate': 'notice',
        'severity': 'warning',
        'title': notice.title,
      });
      await _pump();
      manager.dismissNotice(key, notice);
      expect(state().notices.firstOrNull, isNotNull);
      manager.dismissNotice(key, state().notices.first);
      expect(state().notices.firstOrNull, isNull);
      transport.requestPermission(key.acpSessionId, id: 'root-approval');
      update(key.acpSessionId, {
        'sessionUpdate': 'subagent_update',
        'sessionId': 'child',
        'state': {'state': 'idle', 'stopReason': 'cancelled'},
      });
      await _pump();
      expect(state().pendingPermissions.single.sessionId, key.acpSessionId);
      expect(state().childStates['child']?.status, 'idle');
      await manager.respondToPermission(
        key,
        state().pendingPermissions.single.requestKey,
        'allow',
      );
      await _pump();
      expect(state().pendingPermissions, isEmpty);
    });

    test(
      'stores instructions per host and folder and negotiates append mode',
      () async {
        final connector = _Connector(systemPrompt: true);
        final manager = build(connector);
        final key = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(instructions: 'Use tabs.'),
        );
        final prompt = connector.transports[key.bridgeId]!
            .paramsFor('session/new')
            .single['systemPrompt'];
        expect(prompt, {
          'mode': 'append',
          'content': [
            {'type': 'text', 'text': 'Use tabs.'},
          ],
        });
        expect((await instructions.readEntry(1, '/repo'))?.text, 'Use tabs.');
        expect(await instructions.readEntry(2, '/repo'), isNull);
        expect(await instructions.readEntry(1, '/other'), isNull);
        final unsupported = _Connector();
        final next = build(unsupported);
        final restored = await start(next);
        expect(
          unsupported.transports[restored.bridgeId]!
              .paramsFor('session/new')
              .single
              .containsKey('systemPrompt'),
          isFalse,
        );
        expect(
          next.state.byKeyValue(restored.value)!.warning?.message,
          contains('instructions'),
        );
        final cleared = _Connector(systemPrompt: true);
        final clearKey = await start(
          build(cleared),
          workspace: AcpSessionWorkspaceOptions(instructions: ''),
        );
        expect(
          cleared.transports[clearKey.bridgeId]!
              .paramsFor('session/new')
              .single
              .containsKey('systemPrompt'),
          isFalse,
        );
        expect(await instructions.readEntry(1, '/repo'), isNull);
      },
    );

    test('session/new sends the default servers and resolved directories when '
        'the agent supports them', () async {
      final connector = _Connector(http: true);
      final manager = build(connector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['~/shared', '/repo', '/docs', '/docs'],
        ),
      );

      final params = connector.transports[key.bridgeId]!
          .paramsFor('session/new')
          .single;
      expect(params['cwd'], '/repo');
      expect(params['mcpServers'], [_stdio.toAcpJson(), _http.toAcpJson()]);
      expect(params['additionalDirectories'], ['/home/test/shared', '/docs']);
      expect(manager.state.byKeyValue(key.value)!.warning, isNull);
    });

    test(
      'filters servers by advertised transports and surfaces a notice',
      () async {
        final connector = _Connector(additionalDirectories: false);
        final manager = build(connector);
        final key = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(
            mcpServerIds: const ['mcp-stdio', 'mcp-http', 'mcp-sse'],
            additionalDirectories: const ['/docs'],
          ),
        );

        final params = connector.transports[key.bridgeId]!
            .paramsFor('session/new')
            .single;
        expect(params['mcpServers'], [_stdio.toAcpJson()]);
        expect(params.containsKey('additionalDirectories'), isFalse);
        final warning = manager.state.byKeyValue(key.value)!.warning!;
        expect(warning.kind, AcpSessionErrorKind.unsupportedCapability);
        expect(warning.message, contains('2 MCP servers were skipped'));
        expect(warning.message, contains('additional directories'));
        expect(warning.message, isNot(contains('github')));
      },
    );

    test('an explicit empty selection sends no servers', () async {
      final connector = _Connector(http: true);
      final manager = build(connector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(mcpServerIds: const []),
      );
      final params = connector.transports[key.bridgeId]!
          .paramsFor('session/new')
          .single;
      expect(params['mcpServers'], isEmpty);
    });

    test('an unresolvable additional directory fails the launch', () async {
      final connector = _Connector()..unresolvable.add('/missing');
      final manager = build(connector);
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['/missing'],
        ),
      );
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(connector.bridges, isEmpty);
    });

    test('persists the chosen ids and directories with the recent session and '
        're-sends them on reconnect', () async {
      final connector = _Connector(http: true, systemPrompt: true);
      final first = build(connector);
      final key = await start(
        first,
        workspace: AcpSessionWorkspaceOptions(
          instructions: 'Preserve the public API.',
          mcpServerIds: const ['mcp-http'],
          additionalDirectories: const ['/docs'],
        ),
      );
      final recent = (await recents.list()).single;
      expect(recent.mcpServerIds, ['mcp-http']);
      expect(recent.additionalDirectories, ['/docs']);

      // A new default must not leak into the reconnected session.
      await mcpServers.saveServer(_sse.copyWith(useByDefault: true));
      await first.detachSession(key);

      final second = build(connector);
      final result = await second.reconnectSession(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      final load = connector.transports[key.bridgeId]!
          .paramsFor('session/load')
          .single;
      expect((load['systemPrompt']! as Map)['content'], [
        {'type': 'text', 'text': 'Preserve the public API.'},
      ]);
      expect(load['sessionId'], key.acpSessionId);
      expect(load['mcpServers'], [_http.toAcpJson()]);
      expect(load['additionalDirectories'], ['/docs']);
    });

    test('load replays child history without authorizing its folders or confirming its state', () async {
      final terminals = _NoTerminals();
      final connector = _Connector(
        capabilityBinding: AcpHostCapabilityBinding(
          fileSystem: _MemoryFileSystem(),
          terminalExecutor: terminals,
        ),
        onLoad: (transport, id) {
          void update(Map<String, Object?> value) => transport.notify(
            'session/update',
            {'sessionId': 'root', 'update': value},
          );
          update({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'old',
            'title': 'Earlier worker',
            'cwd': '/history',
            'state': {'state': 'running'},
          });
          update({
            'sessionUpdate': 'notice',
            'title': 'Partial history',
            'severity': 'warning',
          });
          update({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'old-monitor',
            'status': 'in_progress',
          });
          transport.reply(id, {});
          update({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'watch',
            'status': 'in_progress',
          });
          update({
            'sessionUpdate': 'subagent_update',
            'sessionId': 'current',
            'state': {'state': 'idle'},
          });
        },
      );
      final manager = build(connector);
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'root',
        cwd: '/repo',
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['/history'],
        ),
      );
      final key = (result as AcpSessionLaunchStarted).key;
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.liveTools.keys, ['watch']);
      expect(state.liveTools['watch']?.status, 'in_progress');
      expect(state.childStates.keys, ['current']);
      expect(state.childStates['current']?.status, 'idle');
      expect(state.notices.firstOrNull?.title, 'Partial history');
      connector.transports[key.bridgeId]!.sendServerRequest('terminal/create', {
        'sessionId': 'old',
        'command': 'pwd',
      });
      await _pump();
      expect(terminals.lastCommand, contains('/repo'));
      await manager.detachSession(key);
      expect(manager.state.byKeyValue(key.value)!.childStates, isEmpty);
      expect(manager.state.byKeyValue(key.value)!.liveTools, isEmpty);
    });

    test('resuming a discovered session through session/load sends the '
        'workspace', () async {
      final connector = _Connector(systemPrompt: true);
      await instructions.write(1, '/repo', 'Review formatting.');
      final manager = build(connector);
      final result = await manager.resumeProviderSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        acpSessionId: 'discovered-1',
        cwd: '/repo',
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['/listed-root'],
        ),
      );
      final key = (result as AcpSessionLaunchStarted).key;
      final load = connector.transports[key.bridgeId]!
          .paramsFor('session/load')
          .single;
      expect((load['systemPrompt']! as Map)['content'], [
        {'type': 'text', 'text': 'Review formatting.'},
      ]);
      expect(load['sessionId'], 'discovered-1');
      // Defaults apply without an explicit choice; HTTP is unsupported here.
      expect(load['mcpServers'], [_stdio.toAcpJson()]);
      expect(load['additionalDirectories'], ['/listed-root']);
    });

    test('fork re-sends the parent session workspace', () async {
      final connector = _Connector(http: true);
      final manager = build(connector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          mcpServerIds: const ['mcp-stdio'],
          additionalDirectories: const ['/docs'],
        ),
      );
      final result = await manager.forkSession(key);
      expect(result, isA<AcpSessionLaunchStarted>());
      final fork = connector.transports[key.bridgeId]!
          .paramsFor('session/fork')
          .single;
      expect(fork['mcpServers'], [_stdio.toAcpJson()]);
      expect(fork['additionalDirectories'], ['/docs']);
      final forkKey = (result as AcpSessionLaunchStarted).key;
      final forkRecent = (await recents.list()).firstWhere(
        (recent) => recent.key == forkKey,
      );
      expect(forkRecent.mcpServerIds, ['mcp-stdio']);
      expect(forkRecent.additionalDirectories, ['/docs']);
    });

    test('fs requests inside an additional directory are allowed', () async {
      final fileSystem = _MemoryFileSystem()
        ..files['/docs/guide.md'] = 'guide'
        ..files['/etc/passwd'] = 'nope'
        // A root that vanished must not make the other roots unusable.
        ..missing.add('/missing-root');
      final connector = _Connector(
        capabilityBinding: AcpHostCapabilityBinding(
          fileSystem: fileSystem,
          terminalExecutor: _NoTerminals(),
        ),
      );
      final manager = build(connector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['/docs', '/missing-root'],
        ),
      );
      final agent = connector.transports[key.bridgeId]!;
      final allowed = agent.sendServerRequest('fs/read_text_file', {
        'sessionId': key.acpSessionId,
        'path': '/docs/guide.md',
      });
      final refused = agent.sendServerRequest('fs/read_text_file', {
        'sessionId': key.acpSessionId,
        'path': '/etc/passwd',
      });
      await _pump();
      expect((agent.responses[allowed]!['result']! as Map)['content'], 'guide');
      expect(agent.responses[refused]!.containsKey('error'), isTrue);
    });

    test('directories an agent was not sent are not opened to it', () async {
      final fileSystem = _MemoryFileSystem()
        ..files['/repo/readme.md'] = 'readme'
        ..files['/docs/guide.md'] = 'guide';
      final connector = _Connector(
        additionalDirectories: false,
        capabilityBinding: AcpHostCapabilityBinding(
          fileSystem: fileSystem,
          terminalExecutor: _NoTerminals(),
        ),
      );
      final manager = build(connector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          additionalDirectories: const ['/docs'],
        ),
      );
      final agent = connector.transports[key.bridgeId]!;
      expect(
        agent
            .paramsFor('session/new')
            .single
            .containsKey('additionalDirectories'),
        isFalse,
      );
      final cwdRead = agent.sendServerRequest('fs/read_text_file', {
        'sessionId': key.acpSessionId,
        'path': '/repo/readme.md',
      });
      final extraRead = agent.sendServerRequest('fs/read_text_file', {
        'sessionId': key.acpSessionId,
        'path': '/docs/guide.md',
      });
      await _pump();
      expect(
        (agent.responses[cwdRead]!['result']! as Map)['content'],
        'readme',
      );
      expect(agent.responses[extraRead]!.containsKey('error'), isTrue);
    });

    test('persists systemPrompt override mode, forks with instructions, and '
        'downgrades safely when override is unsupported', () async {
      // Legacy plain-string write still decodes as append mode.
      await instructions.write(1, '/legacy', 'Legacy text.');
      expect(
        await instructions.readEntry(1, '/legacy'),
        const AcpWorkspaceInstructions(text: 'Legacy text.'),
      );

      final overrideConnector = _Connector(systemPromptOverride: true);
      final manager = build(overrideConnector);
      final key = await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          instructions: 'Replace default.',
          systemPromptMode: AcpSystemPromptMode.override,
        ),
      );
      expect(
        await manager.loadWorkspaceInstructionsEntry(1, '/repo'),
        const AcpWorkspaceInstructions(
          text: 'Replace default.',
          mode: AcpSystemPromptMode.override,
        ),
      );
      expect(
        overrideConnector.transports[key.bridgeId]!
            .paramsFor('session/new')
            .single['systemPrompt'],
        {
          'mode': 'override',
          'content': [
            {'type': 'text', 'text': 'Replace default.'},
          ],
        },
      );

      // Forking preserves workspace instructions and override mode.
      final forkResult = await manager.forkSession(key);
      expect(forkResult, isA<AcpSessionLaunchStarted>());
      expect(
        overrideConnector.transports[key.bridgeId]!
            .paramsFor('session/fork')
            .single['systemPrompt'],
        {
          'mode': 'override',
          'content': [
            {'type': 'text', 'text': 'Replace default.'},
          ],
        },
      );

      // An append-only agent downgrades saved override instructions safely
      // instead of sending mode: 'override'.
      final appendOnlyConnector = _Connector(systemPrompt: true);
      final appendManager = build(appendOnlyConnector);
      final appendKey = await start(appendManager);
      expect(
        appendOnlyConnector.transports[appendKey.bridgeId]!
            .paramsFor('session/new')
            .single['systemPrompt'],
        {
          'mode': 'append',
          'content': [
            {'type': 'text', 'text': 'Replace default.'},
          ],
        },
      );
      expect(
        appendManager.state.byKeyValue(appendKey.value)!.warning?.message,
        contains('appended instead'),
      );
    });

    test(
      'applies explicit systemPromptMode choice to saved instructions even '
      'when instructions text is untouched and peeks saved mode locally',
      () async {
        await instructions.write(1, '/repo', 'Saved instructions.');
        final connector = _Connector(systemPromptOverride: true);
        final manager = build(connector);

        expect(
          await manager.peekSavedWorkspaceInstructionsEntry(1, '/repo'),
          const AcpWorkspaceInstructions(text: 'Saved instructions.'),
        );
        expect(
          await manager.peekSavedWorkspaceInstructionsEntry(1, '~'),
          isNull,
        );

        // Explicit Replace with untouched text applies override to saved text
        // and persists the updated mode.
        final key = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(
            systemPromptMode: AcpSystemPromptMode.override,
          ),
        );
        expect(
          connector.transports[key.bridgeId]!
              .paramsFor('session/new')
              .single['systemPrompt'],
          {
            'mode': 'override',
            'content': [
              {'type': 'text', 'text': 'Saved instructions.'},
            ],
          },
        );
        expect(
          await manager.peekSavedWorkspaceInstructionsEntry(1, '/repo'),
          const AcpWorkspaceInstructions(
            text: 'Saved instructions.',
            mode: AcpSystemPromptMode.override,
          ),
        );

        // Omitting systemPromptMode inherits the saved override mode.
        final inheritedKey = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(),
        );
        expect(
          connector.transports[inheritedKey.bridgeId]!
              .paramsFor('session/new')
              .single['systemPrompt'],
          {
            'mode': 'override',
            'content': [
              {'type': 'text', 'text': 'Saved instructions.'},
            ],
          },
        );
      },
    );

    test(
      'queues concurrent notices, reveals next on dismiss, and caps at 5',
      () async {
        final connector = _Connector();
        final manager = build(connector);
        final key = await start(manager);
        final transport = connector.transports[key.bridgeId]!;
        AcpSessionState state() => manager.state.byKeyValue(key.value)!;

        for (var i = 1; i <= 6; i++) {
          transport.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'notice',
              'severity': 'info',
              'title': 'Notice $i',
            },
          });
        }
        await _pump();
        expect(state().notices.map((n) => n.title), [
          'Notice 2',
          'Notice 3',
          'Notice 4',
          'Notice 5',
          'Notice 6',
        ]);
        expect(state().notices.firstOrNull?.title, 'Notice 2');

        final first = state().notices.first;
        manager.dismissNotice(key, first);
        expect(state().notices.firstOrNull?.title, 'Notice 3');
        expect(state().notices, hasLength(4));

        // Dismissing an already-dismissed notice is a no-op.
        manager.dismissNotice(key, first);
        expect(state().notices.firstOrNull?.title, 'Notice 3');
      },
    );

    test('reconnecting an older session does not overwrite a newer saved '
        'systemPromptMode', () async {
      final connector = _Connector(systemPromptOverride: true);
      final manager = build(connector);

      // Session A starts in /repo with nothing saved -> resolves to append.
      final keyA = await start(manager);
      // Session B starts in /repo saving Replace instructions.
      await start(
        manager,
        workspace: AcpSessionWorkspaceOptions(
          instructions: 'Be terse.',
          systemPromptMode: AcpSystemPromptMode.override,
        ),
      );
      expect(
        await instructions.readEntry(1, '/repo'),
        const AcpWorkspaceInstructions(
          text: 'Be terse.',
          mode: AcpSystemPromptMode.override,
        ),
      );

      // Detach and reconnect A -> must NOT overwrite saved override mode
      // back to append.
      await manager.detachSession(keyA);
      final reconnected = await manager.reconnectSession(
        hostId: keyA.hostId,
        providerId: keyA.providerId,
        bridgeId: keyA.bridgeId,
        acpSessionId: keyA.acpSessionId,
        cwd: '/repo',
      );
      expect(reconnected, isA<AcpSessionLaunchStarted>());

      expect(
        await instructions.readEntry(1, '/repo'),
        const AcpWorkspaceInstructions(
          text: 'Be terse.',
          mode: AcpSystemPromptMode.override,
        ),
      );
      final reconnectTransport = connector.transports[keyA.bridgeId]!;
      expect(
        reconnectTransport.paramsFor('session/resume').last['systemPrompt'],
        {
          'mode': 'override',
          'content': [
            {'type': 'text', 'text': 'Be terse.'},
          ],
        },
      );
    });

    test('agent retry notices append to the bounded notice queue and replace '
        'only an earlier retry notice', () async {
      final connector = _Connector();
      final manager = build(connector);
      final key = await start(manager);
      final transport = connector.transports[key.bridgeId]!;
      AcpSessionState state() => manager.state.byKeyValue(key.value)!;

      transport
        ..notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'notice',
            'severity': 'info',
            'title': 'Protocol notice 1',
          },
        })
        ..notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'notice',
            'severity': 'warning',
            'title': 'Protocol notice 2',
          },
        })
        ..notify('_session/retrying', {
          'sessionId': key.acpSessionId,
          'category': 'rate_limited',
          'detail': 'Attempt 1',
        });
      await _pump();

      expect(state().notices.map((n) => n.title), [
        'Protocol notice 1',
        'Protocol notice 2',
        'Rate limited — retrying',
      ]);

      // A second retry notification replaces only the prior retry notice.
      transport.notify('_session/retrying', {
        'sessionId': key.acpSessionId,
        'category': 'timed_out',
        'detail': 'Attempt 2',
      });
      await _pump();

      expect(state().notices.map((n) => n.title), [
        'Protocol notice 1',
        'Protocol notice 2',
        'Request timed out — retrying',
      ]);
    });
  });
}
