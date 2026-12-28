// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_cursors.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';

import '../../helpers/acp_test_fakes.dart';

const _rewound = (error: null, mayHaveRemoved: true);

/// The rewind failed, and the history is known to be as it was.
final _notRewound = isA<AcpRewindResult>()
    .having((result) => result.error, 'error', isNotNull)
    .having((result) => result.mayHaveRemoved, 'mayHaveRemoved', isFalse);

/// A small ACP agent: answers setup, records `session/fork` params, and
/// pushes session updates on demand or while it answers `session/load`.
/// Frames go out decoded, as a MonkeyMux bridge delivers them, so a test can
/// mark one as replayed.
class _Agent implements AcpDecodedTransport {
  _Agent({
    this.replayOnLoad = const <Map<String, Object?>>[],
    this.afterLoad = const <Map<String, Object?>>[],
    this.onInitialize = const <(String, Map<String, Object?>)>[],
    this.v2 = false,
  });

  /// Speaks ACP v2: a prompt is inserted as a user message with the agent's
  /// id, and `state_update` reports the turn.
  final bool v2;

  /// Live updates, by session, sent while answering `initialize`.
  final List<(String, Map<String, Object?>)> onInitialize;

  List<Map<String, Object?>> replayOnLoad;

  /// When set, `session/load` fails with this JSON-RPC code after its replay.
  int? loadErrorCode;
  int loads = 0;

  /// Live updates sent right after the `session/load` response or error.
  List<Map<String, Object?>> afterLoad;

  /// Live updates of a subagent, by its session, sent after [afterLoad].
  List<(String, Map<String, Object?>)> childrenAfterLoad = const [];

  /// Holds the answer to `session/load` when set.
  Completer<void>? loadGate;
  final _frames = StreamController<AcpDecodedFrame>();
  Map<String, Object?>? initializeParams;
  final forkParams = <Map<String, Object?>>[];

  /// When set, `session/fork` with a cursor fails with this JSON-RPC code.
  int? forkCursorErrorCode;
  final rewindParams = <Map<String, Object?>>[];

  /// Holds the answer to `session/rewind`, after its updates, when set.
  Completer<void>? rewindGate;

  /// When set, `session/rewind` fails with this JSON-RPC code.
  int? rewindErrorCode;

  /// Whether a `session/rewind` that fails removed the history first.
  bool rewindsBeforeError = false;

  /// Takes a `session/rewind` and says nothing about it.
  bool dropsRewind = false;
  final prompts = <String>[];
  var _sessions = 0;
  bool closed = false;

  @override
  Stream<List<int>> get incoming => const Stream<List<int>>.empty();

  @override
  Stream<AcpDecodedFrame> get incomingFrames => _frames.stream;

  @override
  Future<void> write(List<int> bytes) async {
    final message = (jsonDecode(utf8.decode(bytes).trim())! as Map)
        .cast<String, Object?>();
    final id = message['id'];
    final method = message['method'];
    if (id == null || method == null) return;
    final params = (message['params'] as Map?)?.cast<String, Object?>() ?? {};
    switch (method) {
      case 'initialize':
        initializeParams = params;
        for (final (session, update) in onInitialize) {
          push(session, update);
        }
        if (v2) {
          _reply(id, {
            'protocolVersion': 2,
            'info': {'name': 'agent', 'version': '1'},
            'capabilities': {'session': <String, Object?>{}},
          });
          return;
        }
        _reply(id, {
          'protocolVersion': 1,
          'agentCapabilities': {
            'loadSession': true,
            'sessionCapabilities': {'fork': <String, Object?>{}},
          },
        });
      case 'session/new':
        _reply(id, {'sessionId': 'session-${++_sessions}'});
      case 'session/fork':
        forkParams.add(params);
        if (forkCursorErrorCode case final code?
            when params['cursorId'] != null) {
          _push({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': code, 'message': 'Unknown cursor'},
          });
        } else {
          _reply(id, {'sessionId': 'fork-${++_sessions}'});
        }
      case 'session/load':
        loads++;
        for (final update in replayOnLoad) {
          push(params['sessionId']! as String, update);
        }
        await loadGate?.future;
        if (loadErrorCode case final code?) {
          _push({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': code, 'message': 'No'},
          });
        } else {
          _reply(id, <String, Object?>{});
        }
        for (final update in afterLoad) {
          push(params['sessionId']! as String, update);
        }
        for (final (child, update) in childrenAfterLoad) {
          push(child, update);
        }
      case 'session/rewind':
        rewindParams.add(params);
        if (dropsRewind) return;
        final rewound = {
          'sessionUpdate': 'session_rewound',
          'cursorId': params['cursorId'],
        };
        if (rewindErrorCode case final code?) {
          if (rewindsBeforeError) push(params['sessionId']! as String, rewound);
          _push({
            'jsonrpc': '2.0',
            'id': id,
            'error': {'code': code, 'message': 'No'},
          });
          return;
        }
        push(params['sessionId']! as String, rewound);
        unawaited(
          (rewindGate?.future ?? Future<void>.value()).then(
            (_) => _reply(id, <String, Object?>{}),
          ),
        );
      case 'session/prompt' when v2:
        final session = params['sessionId']! as String;
        final text = ((params['prompt']! as List).first as Map)['text'];
        prompts.add('$text');
        final n = prompts.length;
        push(session, {
          'sessionUpdate': 'user_message',
          'messageId': 'u$n',
          'content': params['prompt'],
        });
        _reply(id, {'messageId': 'u$n'});
        push(session, {'sessionUpdate': 'state_update', 'state': 'running'});
        push(
          session,
          _cursor(
            'before:u$n',
            anchor: {
              'type': 'user_message',
              'messageId': 'u$n',
              'position': 'before',
            },
            capabilities: {
              'fork': <String, Object?>{},
              if (n > 1) 'rewind': <String, Object?>{},
            },
          ),
        );
        push(session, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'a$n',
          'content': {'type': 'text', 'text': 'reply $n'},
        });
        push(session, {
          'sessionUpdate': 'state_update',
          'state': 'idle',
          'stopReason': 'end_turn',
        });
      case 'session/prompt':
        _reply(id, {'stopReason': 'end_turn'});
      default:
        _reply(id, <String, Object?>{});
    }
  }

  void push(
    String sessionId,
    Map<String, Object?> update, {
    bool replayed = false,
  }) => _push({
    'jsonrpc': '2.0',
    'method': 'session/update',
    'params': {'sessionId': sessionId, 'update': update},
  }, replayed: replayed);

  void _reply(Object id, Object? result) =>
      _push({'jsonrpc': '2.0', 'id': id, 'result': result});

  void _push(Map<String, Object?> message, {bool replayed = false}) {
    if (closed) return;
    final encoded = jsonEncode(message);
    _frames.add(
      AcpDecodedFrame(
        message: AcpJson.immutableObject(
          (jsonDecode(encoded)! as Map).cast<String, Object?>(),
        ),
        byteLength: utf8.encode(encoded).length,
        isReplay: replayed,
      ),
    );
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _frames.close();
  }
}

class _Connector implements AcpBridgeConnector {
  _Connector(this.newAgent);

  final _Agent Function() newAgent;
  final agents = <String, _Agent>{};
  final bridges = <String>{};
  var _bridgeCount = 0;

  /// Turns the bridges report running, as for a reattach mid-turn.
  int inFlightTurns = 0;

  /// How large the bridges say the conversations are that they replayed.
  int replayedBytes = 0;

  /// Whether the bridges say that the agent has the session open.
  bool agentHasOpen = false;

  /// What the bridges send with the attach.
  void Function(_Agent agent)? replay;

  /// Reads history loads apart from the connection when set.
  AcpHistoryLoadStarter? beginHistoryLoad;

  /// Has the bridges say what a rewind left of the conversation when set.
  Future<String> Function(AcpJsonMap request)? answerHistory;

  MonkeyMuxAcpBridgeMetadata _metadata(String bridgeId) =>
      MonkeyMuxAcpBridgeMetadata(
        id: bridgeId,
        provider: 'Claude Code',
        commandHash: 'hash',
        state: MonkeyMuxAcpProviderState.running,
        clientCount: 0,
        pendingRequestCount: 0,
        inFlightTurnCount: inFlightTurns,
        lastActivity: DateTime(2026),
        startedAt: DateTime(2026),
        nextSequence: 1,
      );

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    final bridgeId = 'bridge-${++_bridgeCount}';
    bridges.add(bridgeId);
    return MonkeyMuxAcpBridgeStartResult(bridgeId: bridgeId);
  }

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => [for (final id in bridges) _metadata(id)];

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd.startsWith('/') ? cwd : '/home/test/$cwd';

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => _metadata(bridgeId);

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    bridges.remove(bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final agent = agents[bridgeId] = newAgent();
    final states = StreamController<MonkeyMuxAcpTransportState>.broadcast();
    final errors = StreamController<MonkeyMuxAcpBridgeException>.broadcast();
    final client = AcpClient(AcpJsonRpcConnection(transport: agent));
    final send = replay;
    final replayed = send == null
        ? Future<void>.value()
        : Future<void>(() {
            send(agent);
            return _pump();
          });
    return AcpBridgeSession(
      client: client,
      readStatus: () => bridgeStatus(hostId, bridgeId),
      transportStates: states.stream,
      transportErrors: errors.stream,
      replayedBytes: (_) => replayedBytes,
      agentHasOpen: (_) => agentHasOpen,
      waitForReplay: () => replayed,
      beginHistoryLoad: beginHistoryLoad,
      pagesHistory: () => answerHistory != null,
      sendsRewoundHistory: () => answerHistory != null,
      requestHistory: (request) => answerHistory!(request),
      onClose: () async {
        await client.close();
        await states.close();
        await errors.close();
      },
    );
  }

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;
}

class _HistoryLoad implements AcpHistoryLoad {
  @override
  Future<void> finish() async {}
}

Future<void> _pump() => pumpAcpEventLoop();

Map<String, Object?> _suggestions(List<String> texts) => {
  'sessionUpdate': 'prompt_suggestions_update',
  'suggestions': [
    for (final text in texts)
      {
        'prompt': [
          {'type': 'text', 'text': text},
        ],
      },
  ],
};

Map<String, Object?> _cursor(
  String id, {
  Map<String, Object?>? anchor,
  Object? capabilities = const _Omitted(),
}) => {
  'sessionUpdate': 'cursor_update',
  'cursorId': id,
  'anchor': ?anchor,
  if (capabilities is! _Omitted) 'capabilities': capabilities,
};

final class _Omitted {
  const _Omitted();
}

const _fork = <String, Object?>{'fork': <String, Object?>{}};

/// Registers session-manager tests for prompt suggestions and cursors.
void registerDomainServicesAcpSessionManagerSuggestionsCursorsTests() {
  group('acp_session_manager suggestions and cursors', () {
    late AppDatabase database;
    late AcpRecentSessionsService recentSessions;
    late _Connector connector;
    late AcpSessionManager manager;

    AcpSessionManager build(
      _Connector custom, {
      DateTime Function() clock = DateTime.now,
    }) {
      final built = AcpSessionManager(
        connector: custom,
        recentSessions: recentSessions,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 10),
        clock: clock,
      );
      addTearDown(built.dispose);
      return built;
    }

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      recentSessions = AcpRecentSessionsService(SettingsService(database));
      connector = _Connector(_Agent.new);
      manager = build(connector);
    });

    tearDown(() => database.close());

    Future<AcpSessionKey> start() async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/repo',
      );
      return (result as AcpSessionLaunchStarted).key;
    }

    test('advertises prompt suggestions and cursors', () async {
      final key = await start();
      final capabilities =
          connector
                  .agents[key.bridgeId]!
                  .initializeParams!['clientCapabilities']!
              as Map;
      expect(
        capabilities['session'],
        allOf(
          containsPair('promptSuggestions', <String, Object?>{}),
          containsPair('cursors', <String, Object?>{}),
          containsPair('rewind', <String, Object?>{}),
        ),
      );
    });

    test('replaces, withdraws and ignores child suggestions', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!;
      List<String> texts() => [
        for (final suggestion
            in manager.state.byKeyValue(key.value)!.promptSuggestions)
          suggestion.text,
      ];

      agent.push(key.acpSessionId, _suggestions(['Run the tests', 'Ship it']));
      await _pump();
      expect(texts(), ['Run the tests', 'Ship it']);

      agent.push(key.acpSessionId, _suggestions(['Fix the lint']));
      await _pump();
      expect(texts(), ['Fix the lint']);

      // A subagent's prediction is not the user's next prompt.
      agent
        ..push(key.acpSessionId, {
          'sessionUpdate': 'subagent_update',
          'sessionId': 'child-1',
          'title': 'Explore',
        })
        ..push('child-1', _suggestions(['Child prompt']));
      await _pump();
      expect(texts(), ['Fix the lint']);

      agent.push(key.acpSessionId, _suggestions(const []));
      await _pump();
      expect(texts(), isEmpty);
    });

    test('drops suggestions once the user sends a prompt', () async {
      final key = await start();
      connector.agents[key.bridgeId]!.push(
        key.acpSessionId,
        _suggestions(['Run the tests']),
      );
      await _pump();
      expect(
        manager.state.byKeyValue(key.value)!.promptSuggestions,
        hasLength(1),
      );

      await manager.prompt(key, const [AcpTextContent('Run the tests')]);
      expect(manager.state.byKeyValue(key.value)!.promptSuggestions, isEmpty);
    });

    test(
      'keeps suggestions replayed by session/load out of the list',
      () async {
        final replaying = _Connector(
          () => _Agent(
            replayOnLoad: [
              _suggestions(['Stale prediction']),
            ],
          ),
        )..bridges.add('replay-bridge');
        final replayManager = build(replaying);
        final launched = await replayManager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: 'replay-bridge',
          acpSessionId: 'stored',
          cwd: '/repo',
        );
        final key = (launched as AcpSessionLaunchStarted).key;
        await _pump();
        expect(
          replayManager.state.byKeyValue(key.value)!.promptSuggestions,
          isEmpty,
        );
      },
    );

    test(
      'keeps suggestions sent right after the session/load response',
      () async {
        final live = _Connector(
          () => _Agent(
            replayOnLoad: [
              _suggestions(['Stale prediction']),
            ],
            afterLoad: [
              _suggestions(['Fresh prediction']),
            ],
          ),
        )..bridges.add('live-bridge');
        final liveManager = build(live);
        final launched = await liveManager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: 'live-bridge',
          acpSessionId: 'stored',
          cwd: '/repo',
        );
        final key = (launched as AcpSessionLaunchStarted).key;
        await _pump();
        expect(
          [
            for (final suggestion
                in liveManager.state.byKeyValue(key.value)!.promptSuggestions)
              suggestion.text,
          ],
          ['Fresh prediction'],
        );
      },
    );

    test('clears suggestions when the chat detaches', () async {
      final key = await start();
      connector.agents[key.bridgeId]!.push(
        key.acpSessionId,
        _suggestions(['Run the tests']),
      );
      await _pump();
      expect(
        manager.state.byKeyValue(key.value)!.promptSuggestions,
        hasLength(1),
      );

      await manager.detachSession(key);
      await _pump();
      expect(manager.state.byKeyValue(key.value)!.promptSuggestions, isEmpty);
    });

    test('applies cursor patches with a fixed anchor', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!;
      bool canFork() =>
          manager.state.byKeyValue(key.value)!.timeline.cursors.canFork('c1');

      agent.push(
        key.acpSessionId,
        _cursor(
          'c1',
          anchor: {
            'type': 'user_message',
            'messageId': 'm1',
            'position': 'before',
          },
          capabilities: _fork,
        ),
      );
      await _pump();
      expect(canFork(), isTrue);

      // Omitted capabilities keep the stored value; a new anchor is ignored.
      agent.push(
        key.acpSessionId,
        _cursor(
          'c1',
          anchor: {
            'type': 'agent_message',
            'messageId': 'm9',
            'position': 'after',
          },
        ),
      );
      await _pump();
      expect(canFork(), isTrue);
      final anchor = manager.state
          .byKeyValue(key.value)!
          .timeline
          .cursors['c1']!
          .anchor!;
      expect(
        (anchor.type, anchor.entityId, anchor.position),
        ('user_message', 'm1', 'before'),
      );

      agent.push(key.acpSessionId, _cursor('c1', capabilities: null));
      await _pump();
      expect(canFork(), isFalse);

      agent.push(key.acpSessionId, _cursor('c1', capabilities: _fork));
      await _pump();
      expect(canFork(), isTrue);

      agent.push(
        key.acpSessionId,
        _cursor('c1', capabilities: const <String, Object?>{}),
      );
      await _pump();
      expect(canFork(), isFalse);

      // A child session's cursor ids mean nothing on the root session.
      agent
        ..push(key.acpSessionId, {
          'sessionUpdate': 'subagent_update',
          'sessionId': 'child-1',
          'title': 'Explore',
        })
        ..push(
          'child-1',
          _cursor(
            'c2',
            anchor: {
              'type': 'user_message',
              'messageId': 'm2',
              'position': 'before',
            },
            capabilities: _fork,
          ),
        );
      await _pump();
      expect(
        manager.state.byKeyValue(key.value)!.timeline.cursors['c2'],
        isNull,
      );
    });

    test('forks at a cursor that grants fork', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..push(
          key.acpSessionId,
          _cursor(
            'c1',
            anchor: {
              'type': 'agent_message',
              'messageId': 'm1',
              'position': 'after',
            },
            capabilities: _fork,
          ),
        );
      await _pump();

      final result = await manager.forkSession(key, cursorId: 'c1');
      expect(result, isA<AcpSessionLaunchStarted>());
      expect(agent.forkParams.single['cursorId'], 'c1');
      expect(agent.forkParams.single['sessionId'], key.acpSessionId);

      // A whole-session fork still omits the cursor.
      await manager.forkSession(key);
      expect(agent.forkParams.last.containsKey('cursorId'), isFalse);
    });

    test('never sends a cursor that does not grant fork', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..push(
          key.acpSessionId,
          _cursor(
            'c1',
            anchor: {
              'type': 'agent_message',
              'messageId': 'm1',
              'position': 'after',
            },
          ),
        );
      await _pump();

      expect(
        await manager.forkSession(key, cursorId: 'c1'),
        isA<AcpSessionLaunchFailed>(),
      );
      expect(
        await manager.forkSession(key, cursorId: 'unknown'),
        isA<AcpSessionLaunchFailed>(),
      );
      expect(agent.forkParams, isEmpty);
    });

    test('stops offering a cursor the agent rejects', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..forkCursorErrorCode = -32602
        ..push(
          key.acpSessionId,
          _cursor(
            'c1',
            anchor: {
              'type': 'agent_message',
              'messageId': 'm1',
              'position': 'after',
            },
            capabilities: _fork,
          ),
        );
      await _pump();

      final result = await manager.forkSession(key, cursorId: 'c1');
      expect(result, isA<AcpSessionLaunchFailed>());
      expect(agent.forkParams, hasLength(1));
      final cursors = manager.state.byKeyValue(key.value)!.timeline.cursors;
      expect(cursors.canFork('c1'), isFalse);
      expect(cursors['c1']!.anchor?.entityId, 'm1');
    });

    group('rewind', () {
      late _Connector speaking;
      late AcpSessionManager v2;
      late _Agent agent;
      late AcpSessionKey key;

      AcpTimeline timeline() => v2.state.byKeyValue(key.value)!.timeline;

      List<String> messages() => [
        for (final entry in timeline().entries.whereType<AcpMessageEntry>())
          entry.content.whereType<AcpTextContent>().map((b) => b.text).join(),
      ];

      Future<void> send(String text) async {
        await v2.prompt(key, [AcpTextContent(text)]);
        await _pump();
      }

      setUp(() async {
        speaking = _Connector(() => _Agent(v2: true));
        v2 = build(speaking);
        final launched = await v2.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          cwd: '/repo',
        );
        key = (launched as AcpSessionLaunchStarted).key;
        agent = speaking.agents[key.bridgeId]!;
        await send('first');
        await send('second');
        expect(messages(), ['first', 'reply 1', 'second', 'reply 2']);
      });

      test('edits a live message the agent named', () async {
        // The entry keeps its local id; the cursor names the agent's.
        expect(acpRewindCursors(timeline()).values, ['before:u2']);
        expect(await v2.rewindSession(key, 'before:u2'), _rewound);
        expect(agent.rewindParams, [
          {'sessionId': key.acpSessionId, 'cursorId': 'before:u2'},
        ]);
        expect(messages(), ['first', 'reply 1']);

        await send('second, edited');
        expect(messages(), ['first', 'reply 1', 'second, edited', 'reply 3']);
      });

      test('holds a prompt sent before the agent is done', () async {
        final gate = agent.rewindGate = Completer<void>();
        final rewinding = v2.rewindSession(key, 'before:u2');
        await _pump();
        final sent = v2.prompt(key, const [AcpTextContent('early')]);
        await _pump();
        expect(agent.prompts, ['first', 'second']);
        final second = await v2.rewindSession(key, 'before:u2');
        expect(second, _notRewound);
        expect(second.error?.retryable, isTrue);

        gate.complete();
        expect(await rewinding, _rewound);
        await sent;
        await _pump();
        expect(agent.prompts, ['first', 'second', 'early']);
        expect(messages(), ['first', 'reply 1', 'early', 'reply 3']);
      });

      test('never asks for a cursor without the grant', () async {
        expect(await v2.rewindSession(key, 'before:u1'), _notRewound);
        expect(await v2.rewindSession(key, 'unknown'), _notRewound);
        expect(agent.rewindParams, isEmpty);
      });

      test('stops offering a cursor the agent rejects', () async {
        agent.rewindErrorCode = -32602;
        expect(await v2.rewindSession(key, 'before:u2'), _notRewound);
        expect(messages(), hasLength(4));
        expect(timeline().cursors.canRewind('before:u2'), isFalse);
        expect(timeline().cursors.canFork('before:u2'), isTrue);
      });

      test('keeps offering a cursor after a failure worth a retry', () async {
        agent.rewindErrorCode = -32603;
        expect(await v2.rewindSession(key, 'before:u2'), _notRewound);
        expect(timeline().cursors.canRewind('before:u2'), isTrue);
        agent.rewindErrorCode = null;
        expect(await v2.rewindSession(key, 'before:u2'), _rewound);
      });

      test('an error after the history went is no failure', () async {
        agent
          ..rewindErrorCode = -32603
          ..rewindsBeforeError = true;
        expect(await v2.rewindSession(key, 'before:u2'), _rewound);
        expect(messages(), ['first', 'reply 1']);
      });

      test('takes the report of a rewind whose answer is lost', () async {
        agent.rewindGate = Completer<void>();
        final rewinding = v2.rewindSession(key, 'before:u2');
        await _pump();
        await agent.close();
        // The report came before the connection went.
        expect(await rewinding, _rewound);
      });

      test('allows for a rewind whose report never came', () async {
        agent.dropsRewind = true;
        final rewinding = v2.rewindSession(key, 'before:u2');
        await _pump();
        await agent.close();
        final result = await rewinding;
        expect(result.error, isNotNull);
        expect(result.mayHaveRemoved, isTrue);
      });

      test('applies a rewind the agent makes on its own', () async {
        agent
          ..push(key.acpSessionId, _suggestions(['Run the tests']))
          ..push(key.acpSessionId, {
            'sessionUpdate': 'session_rewound',
            'cursorId': 'before:u2',
          });
        await _pump();
        expect(messages(), ['first', 'reply 1']);
        final state = v2.state.byKeyValue(key.value)!;
        expect(state.promptSuggestions, isEmpty);
        expect(state.notices, isEmpty);
      });

      test(
        'forgets the subagents it removes, even one still running',
        () async {
          void launch(String child, {String? from}) =>
              agent.push(from ?? key.acpSessionId, {
                'sessionUpdate': 'subagent_update',
                'sessionId': child,
                'title': child,
                'state': {'state': 'running'},
              });
          void work(String child) => agent
            ..push(child, {
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'm-$child',
              'content': {'type': 'text', 'text': 'from $child'},
            })
            ..push(child, {
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'tool-$child',
              'title': 'Search',
              'status': 'in_progress',
            });
          Set<String> shown() {
            final state = v2.state.byKeyValue(key.value)!;
            return {
              ...state.childStates.keys,
              for (final tool in state.liveTools.values) tool.sessionId,
              for (final entry in state.timeline.entries)
                if (entry case AcpActivityRecord(kind: 'child', :final id)) id,
              for (final entry in state.timeline.entries)
                if (entry case AcpMessageEntry(:final parentToolCallId?))
                  ?acpChildSessionId(parentToolCallId),
            };
          }

          launch('kept');
          work('kept');
          await _pump();
          await send('third');
          launch('gone');
          work('gone');
          launch('below', from: 'gone');
          work('below');
          await _pump();
          expect(shown(), {'kept', 'gone', 'below'});

          expect(await v2.rewindSession(key, 'before:u3'), _rewound);
          await _pump();
          expect(shown(), {'kept'});

          // They do not know that they were removed.
          launch('gone');
          work('gone');
          launch('later', from: 'below');
          work('later');
          work('kept');
          await _pump();
          expect(shown(), {'kept'});
          expect(messages(), isNot(contains('from gone')));
        },
      );

      // A bridge replays what another device did while this one was away.
      for (final replayed in [false, true]) {
        test('says so when it cannot tell what was removed'
            '${replayed ? ' while it was away' : ''}', () async {
          agent.push(key.acpSessionId, {
            'sessionUpdate': 'session_rewound',
            'cursorId': 'unknown',
          }, replayed: replayed);
          await _pump();
          expect(messages(), hasLength(4));
          expect(
            v2.state.byKeyValue(key.value)!.notices.single.severity,
            'warning',
          );
        });
      }

      group('to before what is here', () {
        final requests = <AcpJsonMap>[];

        Map<String, Object?> says(
          String id,
          String text, {
          bool user = false,
        }) => {
          'sessionUpdate': user ? 'user_message' : 'agent_message',
          'messageId': id,
          'content': [
            {'type': 'text', 'text': text},
          ],
        };
        Map<String, Object?> before(String id) => _cursor(
          'before:$id',
          anchor: {
            'type': 'user_message',
            'messageId': id,
            'position': 'before',
          },
          capabilities: {
            'fork': <String, Object?>{},
            'rewind': <String, Object?>{},
          },
        );

        /// The host's answer with [updates], the end of what is left.
        String page(
          List<Map<String, Object?>> updates, {
          bool whole = false,
          bool stale = false,
          List<String> children = const [],
        }) => base64Encode(
          gzip.encode(
            utf8.encode(
              jsonEncode({
                'epoch': 2,
                if (stale) 'stale': true,
                if (!whole) 'from': 40,
                'to': 50,
                if (whole) ...{'first': true, 'complete': true},
                if (children.isNotEmpty) 'children': children,
                'frames': [
                  for (final update in updates)
                    {
                      'jsonrpc': '2.0',
                      'method': 'session/update',
                      'params': {
                        'sessionId': key.acpSessionId,
                        'update': update,
                      },
                    },
                ],
              }),
            ),
          ),
        );
        List<Map<String, Object?>> earlier() => [
          says('u-1', 'older', user: true),
          says('a-1', 'older reply'),
          before('u-1'),
        ];

        /// Has the host answer each request with the next of [answers].
        void answer(List<Future<String> Function()> answers) {
          speaking.answerHistory = (request) {
            requests.add(request);
            return answers.removeAt(0)();
          };
        }

        void rewoundElsewhere(String cursorId) => agent.push(key.acpSessionId, {
          'sessionUpdate': 'session_rewound',
          'cursorId': cursorId,
        });

        setUp(requests.clear);

        test('shows what the host says is left', () async {
          answer([() async => page(earlier())]);
          rewoundElsewhere('before:u0');
          await _pump();
          expect(requests, [
            {
              'op': 'page',
              'rewound': 'before:u0',
              'sessionId': key.acpSessionId,
            },
          ]);
          expect(messages(), ['older', 'older reply']);
          final state = v2.state.byKeyValue(key.value)!;
          expect(state.notices, isEmpty);
          expect(state.earlierMessages, AcpEarlierMessages.onHost);
          // Its messages can be edited like any other.
          expect(acpRewindCursors(state.timeline).values, ['before:u-1']);

          await send('third');
          expect(messages(), ['older', 'older reply', 'third', 'reply 3']);
        });

        test('asks too when the place is the first that is here', () async {
          answer([
            () async => page(earlier()),
            () async => throw const SocketException('gone'),
          ]);
          rewoundElsewhere('before:u0');
          await _pump();
          rewoundElsewhere('before:u-1');
          expect(messages(), ['older', 'older reply']);
          await _pump();
          expect(requests.last['rewound'], 'before:u-1');
          // All that is here is known to be gone.
          expect(messages(), isEmpty);
          final state = v2.state.byKeyValue(key.value)!;
          expect(state.notices, isEmpty);
          expect(state.earlierMessages, AcpEarlierMessages.onHost);
        });

        test('knows when that is the whole conversation', () async {
          answer([() async => page(earlier(), whole: true)]);
          rewoundElsewhere('before:u0');
          await _pump();
          expect(
            v2.state.byKeyValue(key.value)!.earlierMessages,
            AcpEarlierMessages.none,
          );
          expect(timeline().overflowed, isFalse);
        });

        test('keeps what came before the host answered', () async {
          final gate = Completer<String>();
          answer([() => gate.future]);
          rewoundElsewhere('before:u0');
          agent
            ..push(key.acpSessionId, says('u9', 'edited there', user: true))
            ..push(key.acpSessionId, before('u9'))
            ..push(key.acpSessionId, says('a9', 'reply 9'));
          await _pump();
          gate.complete(page(earlier()));
          await _pump();
          expect(messages(), [
            'older',
            'older reply',
            'edited there',
            'reply 9',
          ]);
          expect(acpRewindCursors(timeline()).values, [
            'before:u-1',
            'before:u9',
          ]);
        });

        test('takes the answer about the last of two rewinds', () async {
          final gates = [Completer<String>(), Completer<String>()];
          answer([() => gates[0].future, () => gates[1].future]);
          rewoundElsewhere('before:u0');
          await _pump();
          rewoundElsewhere('before:u-1');
          await _pump();
          expect(requests.map((request) => request['rewound']), [
            'before:u0',
            'before:u-1',
          ]);
          gates[1].complete(page([says('a-2', 'oldest reply')]));
          await _pump();
          gates[0].complete(page(earlier()));
          await _pump();
          expect(messages(), ['oldest reply']);
        });

        for (final (how, answers) in [
          ('fails', () async => throw const SocketException('gone')),
          ('no longer knows', () async => null),
        ]) {
          test('says so when the host $how', () async {
            answer([() async => await answers() ?? page([], stale: true)]);
            rewoundElsewhere('before:u0');
            await _pump();
            expect(messages(), ['first', 'reply 1', 'second', 'reply 2']);
            expect(
              v2.state.byKeyValue(key.value)!.notices.single.severity,
              'warning',
            );
          });
        }

        test('edits a message that came in a page', () async {
          const paged = AcpSessionCursor(
            cursorId: 'before:u0',
            anchor: AcpCursorAnchor(
              type: 'user_message',
              entityId: 'u0',
              position: 'before',
            ),
            canFork: true,
            canRewind: true,
          );
          final gate = Completer<String>();
          answer([() => gate.future]);
          // Only the cursor that the page has.
          expect(await v2.rewindSession(key, 'before:u0'), _notRewound);
          expect(
            await v2.rewindSession(key, 'before:u7', paged: paged),
            _notRewound,
          );
          expect(agent.rewindParams, isEmpty);

          var done = false;
          final rewinding = v2
              .rewindSession(key, 'before:u0', paged: paged)
              .whenComplete(() => done = true);
          await _pump();
          expect(agent.rewindParams.single['cursorId'], 'before:u0');
          // What is sent next goes below what is left.
          expect(done, isFalse);
          gate.complete(page(earlier()));
          expect(await rewinding, _rewound);
          expect(messages(), ['older', 'older reply']);
          await send('edited');
          expect(messages(), ['older', 'older reply', 'edited', 'reply 3']);
        });

        for (final fails in [false, true]) {
          test('waits for a rewind elsewhere that came after its own'
              '${fails ? ', also when that fails' : ''}', () async {
            const paged = AcpSessionCursor(
              cursorId: 'before:u0',
              canFork: true,
              canRewind: true,
            );
            if (fails) {
              agent
                ..rewindErrorCode = -32603
                ..rewindsBeforeError = true;
            }
            final gates = [Completer<String>(), Completer<String>()];
            answer([() => gates[0].future, () => gates[1].future]);
            var done = false;
            final rewinding = v2
                .rewindSession(key, 'before:u0', paged: paged)
                .whenComplete(() => done = true);
            await _pump();
            rewoundElsewhere('before:u-1');
            await _pump();
            expect(requests, hasLength(2));
            gates[0].complete(page(earlier()));
            await _pump();
            expect(done, isFalse);
            gates[1].complete(page([says('a-2', 'oldest')]));
            expect(await rewinding, _rewound);
            expect(messages(), ['oldest']);
          });
        }

        test('edits one whose cursor only got a new place since', () async {
          const paged = AcpSessionCursor(
            cursorId: 'before:u0',
            canFork: true,
            canRewind: true,
          );
          // It says nothing of what the cursor grants.
          agent.push(
            key.acpSessionId,
            {...before('u0')}..remove('capabilities'),
          );
          await _pump();
          expect(timeline().cursors.canRewind('before:u0'), isFalse);
          answer([() async => page(earlier())]);
          expect(
            await v2.rewindSession(key, 'before:u0', paged: paged),
            _rewound,
          );
          expect(messages(), ['older', 'older reply']);
        });

        test('stops offering a paged cursor the agent rejects', () async {
          const paged = AcpSessionCursor(
            cursorId: 'before:u0',
            anchor: AcpCursorAnchor(
              type: 'user_message',
              entityId: 'u0',
              position: 'before',
            ),
            canFork: true,
            canRewind: true,
          );
          agent.rewindErrorCode = -32602;
          expect(
            await v2.rewindSession(key, 'before:u0', paged: paged),
            _notRewound,
          );
          final cursor = timeline().cursors['before:u0'];
          expect(cursor?.canRewind, isFalse);
          expect(cursor?.canFork, isTrue);
          expect(cursor?.anchor?.entityId, 'u0');
        });

        void launch(String child) => agent.push(key.acpSessionId, {
          'sessionUpdate': 'subagent_update',
          'sessionId': child,
          'title': child,
          'state': {'state': 'running'},
        });
        void work(String child, String text) =>
            agent.push(child, says('m-$child-$text', text));

        test('keeps the subagents from before the part it gets', () async {
          launch('early');
          launch('gone');
          await _pump();
          final gate = Completer<String>();
          answer([() => gate.future]);
          rewoundElsewhere('before:u0');
          work('early', 'on');
          work('gone', 'late');
          await _pump();
          gate.complete(page(earlier(), children: ['early']));
          await _pump();
          work('early', 'and on');
          work('gone', 'later');
          await _pump();
          expect(messages(), ['older', 'older reply', 'on', 'and on']);
          expect(v2.state.byKeyValue(key.value)!.childStates.keys, ['early']);
        });

        test('forgets one it removes that started long before', () async {
          launch('gone');
          launch('left');
          await _pump();
          // More than the timeline holds.
          for (var i = 0; i < 2000; i++) {
            agent.push(key.acpSessionId, says('m$i', 'message $i'));
          }
          await _pump();
          Iterable<String> running() =>
              v2.state.byKeyValue(key.value)!.childStates.keys;
          expect(running(), ['gone', 'left']);
          expect(timeline().entries.whereType<AcpActivityRecord>(), isEmpty);
          final gate = Completer<String>();
          answer([() => gate.future]);
          rewoundElsewhere('before:u0');
          launch('since');
          await _pump();
          gate.complete(page(earlier(), children: ['left']));
          await _pump();
          expect(messages(), ['older', 'older reply']);
          expect(running(), ['left', 'since']);
        });

        test('keeps one that started before all that is here', () async {
          launch('left');
          agent
            ..push(key.acpSessionId, says('u3', 'third', user: true))
            ..push(key.acpSessionId, before('u3'));
          // With these the timeline holds no more.
          for (var i = 0; i < 1999; i++) {
            agent.push(key.acpSessionId, says('m$i', 'message $i'));
          }
          await _pump();
          expect(messages().first, 'third');
          answer([() async => throw const SocketException('gone')]);
          rewoundElsewhere('before:u3');
          await _pump();
          expect(requests, hasLength(1));
          expect(messages(), isEmpty);
          expect(v2.state.byKeyValue(key.value)!.childStates.keys, ['left']);
        });

        test('hears a subagent again that the host says is left', () async {
          launch('early');
          answer([
            () async => page([says('a-2', 'oldest')], children: ['early']),
          ]);
          agent.push(key.acpSessionId, before('u1'));
          await _pump();
          // All that is here goes, without asking the host.
          rewoundElsewhere('before:u1');
          await _pump();
          work('early', 'unheard');
          agent.push(key.acpSessionId, says('u9', 'edited', user: true));
          await _pump();
          expect(messages(), ['edited']);
          rewoundElsewhere('before:u0');
          await _pump();
          work('early', 'on');
          await _pump();
          expect(messages(), ['oldest', 'on']);
        });

        test('keeps the subagents from before a place it knows', () async {
          launch('early');
          answer([
            () async => page(earlier(), children: ['early']),
            () async => throw const SocketException('gone'),
          ]);
          rewoundElsewhere('before:u0');
          await _pump();
          launch('gone');
          await _pump();
          rewoundElsewhere('before:u-1');
          await _pump();
          expect(requests, hasLength(2));
          work('early', 'on');
          work('gone', 'late');
          await _pump();
          expect(messages(), ['on']);
          expect(v2.state.byKeyValue(key.value)!.childStates.keys, ['early']);
        });

        test('forgets the subagents it removes', () async {
          launch('gone');
          launch('left');
          await _pump();
          final gate = Completer<String>();
          answer([() => gate.future]);
          rewoundElsewhere('before:u0');
          work('gone', 'late');
          work('left', 'on');
          await _pump();
          gate.complete(
            page([
              ...earlier(),
              {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'left',
                'title': 'left',
                'state': {'state': 'running'},
              },
            ]),
          );
          await _pump();
          work('gone', 'later');
          work('left', 'and on');
          await _pump();
          expect(messages(), ['older', 'older reply', 'on', 'and on']);
          expect(v2.state.byKeyValue(key.value)!.childStates.keys, ['left']);
        });
      });

      test('leaves an empty chat when nothing was before it', () async {
        speaking.answerHistory = (_) => fail('There is nothing to ask for.');
        agent.push(
          key.acpSessionId,
          _cursor(
            'start',
            anchor: {
              'type': 'user_message',
              'messageId': 'u1',
              'position': 'before',
            },
            capabilities: {'rewind': <String, Object?>{}},
          ),
        );
        await _pump();
        expect(await v2.rewindSession(key, 'start'), _rewound);
        expect(messages(), isEmpty);
      });

      test('follows a rewind made while it was away', () async {
        agent
          ..push(key.acpSessionId, {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'gone',
            'title': 'gone',
            'state': {'state': 'running'},
          })
          ..push(key.acpSessionId, _suggestions(['Run the tests']));
        await _pump();
        expect(
          v2.state.byKeyValue(key.value)!.childStates.keys,
          contains('gone'),
        );
        agent.push(key.acpSessionId, {
          'sessionUpdate': 'session_rewound',
          'cursorId': 'before:u2',
        }, replayed: true);
        await _pump();
        final state = v2.state.byKeyValue(key.value)!;
        expect(messages(), ['first', 'reply 1']);
        expect(state.childStates, isEmpty);
        expect(state.promptSuggestions, isEmpty);
        expect(state.notices, isEmpty);
      });
    });

    // Joining a turn under way, the chat loads its history again at the end.
    // A worker reads that history apart from what the chat takes up.
    for (final (fails, worker) in [
      (true, false),
      (false, false),
      (true, true),
      (false, true),
    ]) {
      test(
        'a load ${worker ? 'read by a worker ' : ''}that ${fails ? 'fails leaves a removed subagent gone' : 'succeeds brings a removed subagent back'}',
        () async {
          const launch = {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'gone',
            'title': 'gone',
            'state': {'state': 'running'},
          };
          Map<String, Object?> answer(String id) => {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': id,
            'content': {'type': 'text', 'text': id},
          };
          final agent = _Agent(replayOnLoad: [answer('m1')]);
          final joining = _Connector(() => agent)
            ..bridges.add('bridge')
            ..inFlightTurns = 1;
          AcpTimelineBuilder? history;
          joining.beginHistoryLoad =
              ({
                required sessionId,
                required loadRequestId,
                required maxFrameBytes,
                required childParents,
                required toolCallDefaults,
                required onTimeline,
                required onChildSession,
              }) {
                final read = history;
                if (read == null) return null;
                scheduleMicrotask(() {
                  onTimeline(read, 2);
                  agent.loadGate!.complete();
                });
                return _HistoryLoad();
              };
          final manager = build(joining);
          final launched = await manager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            bridgeId: 'bridge',
            acpSessionId: 'stored',
            cwd: '/repo',
          );
          final key = (launched as AcpSessionLaunchStarted).key;
          bool shown() {
            final state = manager.state.byKeyValue(key.value)!;
            return state.childStates.containsKey('gone') ||
                state.timeline.entries.any(
                  (entry) =>
                      entry is AcpActivityRecord && entry.kind == 'child' ||
                      entry is AcpMessageEntry &&
                          entry.parentToolCallId != null,
                );
          }

          agent
            ..push('stored', answer('m2'))
            ..push(
              'stored',
              _cursor(
                'c1',
                anchor: {
                  'type': 'agent_message',
                  'messageId': 'm2',
                  'position': 'before',
                },
                capabilities: {'rewind': <String, Object?>{}},
              ),
            )
            ..push('stored', launch);
          await _pump();
          expect(shown(), isTrue);
          agent.push('stored', {
            'sessionUpdate': 'session_rewound',
            'cursorId': 'c1',
          });
          await _pump();
          expect(shown(), isFalse);

          final loads = agent.loads;
          agent
            ..replayOnLoad = worker ? [] : [answer('m1'), launch]
            ..afterLoad = worker ? [] : [launch]
            ..childrenAfterLoad = [('gone', answer('g0'))]
            ..loadErrorCode = fails ? -32603 : null;
          if (worker) {
            agent.loadGate = Completer<void>();
            history = AcpTimelineBuilder()
              ..apply(AcpSessionUpdate.fromJson(answer('m1')))
              ..apply(AcpSessionUpdate.fromJson(launch));
          }
          joining.inFlightTurns = 0;
          await _pump();
          await _pump();
          expect(agent.loads, loads + 1);
          expect(shown(), !fails);
          // Nor is what it said right after the answer lost.
          expect(
            manager.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>()
                .map((entry) => entry.messageId),
            fails ? isNot(contains('g0')) : contains('g0'),
          );
          agent
            ..push('stored', launch)
            ..push('gone', answer('g1'));
          await _pump();
          expect(shown(), !fails);
        },
      );
    }

    test('a chat opened since shows no subagent a rewind removed', () async {
      final agent = _Agent();
      final manager = build(_Connector(() => agent)..bridges.add('bridge'));
      final launched = await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        bridgeId: 'bridge',
        acpSessionId: 'stored',
        cwd: '/repo',
      );
      final key = (launched as AcpSessionLaunchStarted).key;
      for (final (child, removed) in [('gone', true), ('new', false)]) {
        agent
          ..push('stored', {
            'sessionUpdate': 'subagent_update',
            'sessionId': child,
            'title': child,
            'state': {'state': 'idle', 'stopReason': 'cancelled'},
            if (removed)
              '_meta': {
                'monkeyssh': {'removed': true},
              },
          })
          ..push(child, {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'from-$child',
            'content': {'type': 'text', 'text': 'Late'},
          });
      }
      await _pump();
      final state = manager.state.byKeyValue(key.value)!;
      expect(state.childStates.keys, ['new']);
      expect(
        [
          for (final entry in state.timeline.entries)
            if (entry is AcpActivityRecord)
              entry.id
            else if (entry is AcpMessageEntry)
              entry.messageId,
        ],
        ['new', 'from-new'],
      );
    });

    test('times live messages and leaves loaded history untimed', () async {
      final time = DateTime(2026, 11, 29, 21, 42);
      final replaying = _Connector(
        () => _Agent(
          replayOnLoad: [
            {
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'old',
              'content': {'type': 'text', 'text': 'From history'},
            },
          ],
        ),
      )..bridges.add('replay-bridge');
      final timed = build(replaying, clock: () => time);
      final launched = await timed.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        bridgeId: 'replay-bridge',
        acpSessionId: 'stored',
        cwd: '/repo',
      );
      final key = (launched as AcpSessionLaunchStarted).key;
      replaying.agents['replay-bridge']!.push(key.acpSessionId, {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'new',
        'content': {'type': 'text', 'text': 'Live reply'},
      });
      await _pump();

      final messages = {
        for (final entry
            in timed.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>())
          entry.messageId: entry.startedAt,
      };
      expect(messages, {'old': null, 'new': time});
    });

    test('times live output that arrives while reattaching mid-turn', () async {
      final time = DateTime(2026, 11, 29, 21, 42);
      final reattaching =
          _Connector(
              () => _Agent(
                onInitialize: [
                  (
                    'running',
                    {
                      'sessionUpdate': 'agent_message_chunk',
                      'messageId': 'live-turn',
                      'content': {'type': 'text', 'text': 'Still working'},
                    },
                  ),
                ],
              ),
            )
            ..bridges.add('busy-bridge')
            ..inFlightTurns = 1;
      final timed = build(reattaching, clock: () => time);
      final launched = await timed.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        bridgeId: 'busy-bridge',
        acpSessionId: 'running',
        cwd: '/repo',
      );
      final key = (launched as AcpSessionLaunchStarted).key;
      await _pump();
      final message = timed.state
          .byKeyValue(key.value)!
          .timeline
          .entries
          .whereType<AcpMessageEntry>()
          .single;
      expect(reattaching.agents['busy-bridge']!.initializeParams, isNotNull);
      expect(message.startedAt, time);
    });

    test('joining a workspace chat before Codex echoes its initial prompt '
        'shows the prompt once', () async {
      connector
        ..bridges.add('busy-bridge')
        ..inFlightTurns = 1;
      final launched = await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.codex,
        bridgeId: 'busy-bridge',
        acpSessionId: 'running',
        cwd: '/repo',
      );
      final key = (launched as AcpSessionLaunchStarted).key;
      final agent = connector.agents[key.bridgeId]!;
      const prompt = {
        'sessionUpdate': 'user_message_chunk',
        'content': {'type': 'text', 'text': 'Review this change'},
      };
      // The bridge already forwarded the prompt. Its replay precedes the
      // provider's live echo and session/prompt acknowledgement.
      agent
        ..push(key.acpSessionId, {
          ...prompt,
          'messageId': 'monkeymux-input-busy-bridge-1',
        }, replayed: true)
        ..push(key.acpSessionId, {...prompt, 'messageId': 'codex-1'})
        ..push(key.acpSessionId, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'reply',
          'content': {'type': 'text', 'text': 'Looking now'},
        });
      Iterable<AcpMessageEntry> shown() => manager.state
          .byKeyValue(key.value)!
          .timeline
          .entries
          .whereType<AcpMessageEntry>();
      // The reply is pushed last: once it shows, all three were applied.
      for (var turn = 0; turn < 500; turn++) {
        await _pump();
        if (shown().any((entry) => entry.messageId == 'reply')) break;
      }

      final messages = shown();
      expect(messages.map((entry) => entry.messageId), ['codex-1', 'reply']);
      expect(
        (messages.first.content.single as AcpTextContent).text,
        'Review this change',
      );
      expect(messages.first.startedAt, isNotNull);
    });

    group('a long chat joined before its prompt is echoed', () {
      Map<String, Object?> says(String text, String id, {String by = 'user'}) =>
          {
            'sessionUpdate': '${by}_message_chunk',
            'messageId': id,
            'content': {'type': 'text', 'text': text},
          };

      Future<(_Agent, List<String>)> join(
        List<Map<String, Object?>> live,
      ) async {
        connector
          ..bridges.add('busy-bridge')
          ..inFlightTurns = 1
          ..replayedBytes = 3 * 1024 * 1024
          ..agentHasOpen = true
          ..replay = (agent) => agent
            ..push(
              'running',
              says('Before', 'old', by: 'agent'),
              replayed: true,
            )
            ..push(
              'running',
              says('Review this', 'monkeymux-input-busy-bridge-1'),
              replayed: true,
            );
        final launched = await manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.codex,
          bridgeId: 'busy-bridge',
          acpSessionId: 'running',
          cwd: '/repo',
        );
        final key = (launched as AcpSessionLaunchStarted).key;
        final agent = connector.agents[key.bridgeId]!;
        for (final update in live) {
          agent.push(key.acpSessionId, update);
        }
        await _pump();
        connector.inFlightTurns = 0;
        await _pump();
        await _pump();
        return (
          agent,
          [
            for (final entry
                in manager.state
                    .byKeyValue(key.value)!
                    .timeline
                    .entries
                    .whereType<AcpMessageEntry>())
              entry.content.cast<AcpTextContent>().map((c) => c.text).join(),
          ],
        );
      }

      for (final (how, echo) in [
        ('whole', [says('Review this', 'codex-1')]),
        ('in parts', [says('Review ', 'codex-1'), says('this', 'codex-1')]),
      ]) {
        test('is not loaded after an echo $how', () async {
          final (agent, texts) = await join([
            ...echo,
            says('Looking', 'reply', by: 'agent'),
          ]);
          expect(agent.loads, 0);
          expect(texts, ['Before', 'Review this', 'Looking']);
        });
      }

      test('is loaded after a load it does not listen for', () async {
        final (agent, _) = await join([
          says('The first prompt', 'old-prompt'),
          says('Before', 'old', by: 'agent'),
        ]);
        expect(agent.loads, 1);
      });
    });

    test('leaves a bridge-replayed message untimed', () async {
      final time = DateTime(2026, 11, 29, 21, 42);
      final timed = build(connector, clock: () => time);
      final result = await timed.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.claudeAgent,
        cwd: '/repo',
      );
      final key = (result as AcpSessionLaunchStarted).key;
      connector.agents[key.bridgeId]!
        ..push(key.acpSessionId, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'replayed',
          'content': {'type': 'text', 'text': 'Sent while away'},
        }, replayed: true)
        ..push(key.acpSessionId, {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'live',
          'content': {'type': 'text', 'text': 'Live reply'},
        });
      await _pump();
      final messages = {
        for (final entry
            in timed.state
                .byKeyValue(key.value)!
                .timeline
                .entries
                .whereType<AcpMessageEntry>())
          entry.messageId: entry.startedAt,
      };
      expect(messages, {'replayed': null, 'live': time});
    });
  });
}
