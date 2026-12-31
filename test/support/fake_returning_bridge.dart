import 'dart:async';

import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';

import '../helpers/mocks.dart';
import 'fake_acp_bridge.dart';
import 'fake_history_host.dart';

/// A bridge that keeps running while the app is away, with an agent that works
/// on. It sends a returning app what the helper sends, see `acp_bridge.go` and
/// `acp_transcript_pages.go`.
class FakeReturningBridge {
  /// Creates a bridge whose chat has [turns] turns, with an agent that speaks
  /// [version] of the protocol.
  FakeReturningBridge({
    int turns = 60,
    this.providerId = AcpBuiltinProviderIds.copilotCli,
    this.version = 1,
  }) {
    when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_10.2');
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
      (_) async => (channel = FakeAcpBridgeChannel(id, _receive)).session,
    );
    addTurns(turns);
  }

  /// The ID of the bridge.
  static const id = '0123456789abcdef0123456789abcdef';

  /// The key of the chat with an agent of [providerId].
  static AcpSessionKey keyOf([
    String providerId = AcpBuiltinProviderIds.copilotCli,
  ]) => AcpSessionKey.of(
    hostId: 1,
    providerId: providerId,
    bridgeId: id,
    acpSessionId: FakeHistoryHost.sessionId,
  );

  /// Which agent this is.
  final String providerId;

  /// The version of the protocol that the agent speaks.
  final int version;

  /// How many turns come with a fresh attach, and how many if the app asks for
  /// a shorter end.
  static const longTail = 30;

  /// See [longTail].
  static const shortTail = 10;

  /// How many turns count as recent.
  static const recent = 20;

  /// The connection that the app opens to the bridge.
  final client = MockSshClient();

  /// The conversation.
  final history = FakeHistoryHost(turns: 0);

  /// The newest connection.
  late FakeAcpBridgeChannel channel;

  /// The conversation as the bridge keeps it, and what it published, by
  /// sequence from 1.
  final _transcript = <Map<String, Object?>>[];
  final _published = <Map<String, Object?>>[];

  /// Unanswered requests of the agent, by ID, with their sequence.
  final pending = <String, int>{};

  /// The hello of each attach.
  final hellos = <Map<String, Object?>>[];

  /// What the agent was asked, by method.
  final asked = <String>[];

  /// The prompts that reached the agent.
  final prompts = <String>[];

  /// What the app answered to the agent's requests.
  final answers = <Object?>[];

  /// The request ID of the turn that runs.
  Object? turn;

  /// Whether the bridge says from where its output is recent.
  bool tellsRecent = true;

  /// Where another device last went back in the conversation.
  int? _replacedAt;

  /// The session that the bridge was last asked to set up.
  String sessionId = FakeHistoryHost.sessionId;

  /// Whether the bridge lacks a part of the conversation.
  bool lossy = false;

  /// The first output that the bridge still has.
  int _retainedFrom = 1;

  /// Whether a prompt is lost on its way.
  bool losesPrompts = false;

  /// Holds back the second half of a fresh attach until it completes.
  Completer<void>? tailGate;

  /// What happens right before the next attach.
  void Function()? beforeAttach;

  /// Connects the app to this bridge.
  RealTransportAcpBridgeConnector connector(DiagnosticsLogger diagnostics) =>
      RealTransportAcpBridgeConnector(
        client: client,
        diagnostics: diagnostics,
        metadataBuilder: (_) => metadata,
      )..availableBridges.add(id);

  Map<String, Object?> _notification(Map<String, Object?> update) => {
    'jsonrpc': '2.0',
    'method': 'session/update',
    'params': {'sessionId': FakeHistoryHost.sessionId, 'update': update},
  };

  void _publish(Map<String, Object?> data) {
    _published.add(data);
    if (hellos.isNotEmpty && !_attaching) _send(_published.length);
  }

  void _send(int sequence) => channel.send({
    'type': 'output',
    'sequence': sequence,
    'data': _published[sequence - 1],
  });

  /// Has the agent work on by itself, for prompts of another device or, without
  /// [prompts], for none.
  void addTurns(int turns, {bool prompts = true}) {
    for (var turn = 0; turn < turns; turn++) {
      _say(history.addTurn().skip(prompts ? 0 : 1).toList());
    }
  }

  /// Has the agent say much that is not a part of the conversation.
  void tellMuch() {
    for (var used = 0; used < 3 * recent; used++) {
      _publish(
        _notification({
          'sessionUpdate': 'usage_update',
          'used': used,
          'size': 99,
        }),
      );
    }
  }

  void _say(List<Map<String, Object?>> updates) {
    final said = updates.map(_inVersion).toList();
    _transcript.addAll(said);
    said.map(_notification).forEach(_publish);
  }

  /// Has [update] as an agent of [version] says it.
  Map<String, Object?> _inVersion(Map<String, Object?> update) =>
      switch (update['sessionUpdate']) {
        'user_message_chunk' when version == 2 => {
          'sessionUpdate': 'user_message',
          'messageId': 'id of ${(update['content']! as Map)['text']}',
          'content': [update['content']],
        },
        'tool_call' when version == 2 => {
          ...update,
          'sessionUpdate': 'tool_call_update',
        },
        _ => update,
      };

  /// Says that the turn runs or, with [usage], that it has ended.
  void _tellState(String state, {Map<String, Object?>? usage}) => _publish(
    _notification({
      'sessionUpdate': 'state_update',
      'state': state,
      if (state == 'idle') 'stopReason': 'end_turn',
      'usage': ?usage,
    }),
  );

  var _rest = <Map<String, Object?>>[];

  /// Has the agent begin to answer the prompt.
  void work() => _say([_rest.removeAt(0)]);

  /// Has the agent end the turn that a prompt began, for which it used
  /// [tokens].
  void finish({int? tokens}) {
    _say(_rest);
    _rest = [];
    final id = turn;
    turn = null;
    if (version == 2) {
      return _tellState(
        'idle',
        usage: tokens == null
            ? null
            : {'totalTokens': tokens, 'inputTokens': tokens, 'outputTokens': 0},
      );
    }
    _publish({
      'jsonrpc': '2.0',
      'id': id,
      'result': {'stopReason': 'end_turn'},
    });
  }

  /// Has the agent ask for a permission.
  void ask(String id) {
    pending[id] = _published.length + 1;
    _publish({
      'jsonrpc': '2.0',
      'id': id,
      'method': 'session/request_permission',
      'params': {
        'sessionId': FakeHistoryHost.sessionId,
        'toolCall': {'toolCallId': 'tool-$id', 'title': 'Asked $id'},
        'options': [
          {'optionId': 'yes', 'name': 'Yes', 'kind': 'allow_once'},
        ],
      },
    });
  }

  /// Has another device send the next prompt, which its turn then begins with.
  void askElsewhere() => channel.send({
    'type': 'output',
    'data': {
      'jsonrpc': '2.0',
      'method': kAcpPeerPromptMethod,
      'params': {
        'sessionId': FakeHistoryHost.sessionId,
        'requestId': 'elsewhere',
        'prompt': [
          {'type': 'text', 'text': FakeHistoryHost.promptOf(history.turns)},
        ],
      },
    },
  });

  /// Has a tool of the last turn print 2.4 MB.
  void printMuch() => _say([
    for (var part = 0; part < 4; part++)
      {
        'sessionUpdate': 'tool_call_update',
        'toolCallId': 'tool-${history.turns - 1}',
        'content': [
          {
            'type': 'content',
            'content': {'type': 'text', 'text': '$part' * (600 * 1024)},
          },
        ],
      },
  ]);

  /// Has the agent say that a subagent works.
  void startSubagent() => _say([
    {'sessionUpdate': 'subagent_update', 'sessionId': 'child', 'title': 'Side'},
  ]);

  /// Has a subagent of the last turn say something.
  void goOnBeside() => _say([
    {
      'sessionUpdate': 'agent_message_chunk',
      'content': {'type': 'text', 'text': 'Beside'},
      '_meta': {'parentToolCallId': 'tool-${history.turns - 1}'},
    },
  ]);

  /// Has another device take back the last [turns] turns.
  void rewindElsewhere(int turns) {
    final told = history.rewind(turns: history.turns - turns);
    _transcript.length -= 3 * turns;
    told.map(_notification).forEach(_publish);
    _replacedAt = _published.length;
  }

  /// Has the bridge drop all output but the newest.
  void forget() => _retainedFrom = _published.length;

  /// Has another device answer the request [id].
  void answerElsewhere(String id) {
    pending.remove(id);
    _publish({
      'jsonrpc': '2.0',
      'method': kAcpPeerRequestResolvedMethod,
      'params': {'requestId': id},
    });
  }

  int? get _recentFrom {
    final from = _published.length - 3 * recent + 1;
    return tellsRecent && from > 1 ? from : null;
  }

  /// What the bridge says of itself.
  MonkeyMuxAcpBridgeMetadata get metadata => MonkeyMuxAcpBridgeMetadata(
    id: id,
    providerId: providerId,
    provider: 'Copilot CLI',
    commandHash: 'a' * 64,
    state: MonkeyMuxAcpProviderState.running,
    clientCount: 0,
    pendingRequestCount: pending.length,
    inFlightTurnCount: turn == null ? 0 : 1,
    lastActivity: DateTime.utc(2026),
    startedAt: DateTime.utc(2026),
    nextSequence: _published.length,
    recentFrom: _recentFrom,
    replacedAt: _replacedAt,
    sessionId: sessionId,
  );

  Map<String, Object?> get _metadata => {
    'id': id,
    'providerId': providerId,
    'provider': 'Copilot CLI',
    'commandHash': 'a' * 64,
    'state': 'running',
    'sessionId': sessionId,
    'clientCount': 1,
    'pendingRequestCount': pending.length,
    'inFlightTurnCount': turn == null ? 0 : 1,
    'lastActivityUnix': DateTime.utc(2026).millisecondsSinceEpoch ~/ 1000,
    'startedAtUnix': DateTime.utc(2026).millisecondsSinceEpoch ~/ 1000,
    'nextSequence': _published.length,
    'recentFrom': ?_recentFrom,
    'replacedAt': ?_replacedAt,
  };

  bool _attaching = false;

  /// What waits until all of the attach is sent.
  final _held = <Map<String, Object?>>[];

  void _reply(Map<String, Object?> frame) =>
      _attaching ? _held.add(frame) : channel.send(frame);

  Future<void> _attach(
    FakeAcpBridgeChannel channel,
    Map<String, Object?> hello,
  ) async {
    hellos.add(hello);
    final last = hello['lastAck']! as int;
    final fresh = last == 0;
    _attaching = true;
    beforeAttach?.call();
    beforeAttach = null;
    final published = _published.length;
    _held.clear();
    channel
      ..send({
        'type': 'hello',
        'clientId': 'fedcba9876543210fedcba9876543210',
        'canSend': true,
        'openSessions': [FakeHistoryHost.sessionId],
        if (fresh) 'replayMode': 'pending',
        'capabilities': [
          'transcript_tail',
          monkeyMuxAcpHistoryPagesCapability,
          monkeyMuxAcpHistoryRewindsCapability,
          monkeyMuxAcpSharedAttachCapability,
          monkeyMuxAcpWriterLeaseCapability,
        ],
        'bridge': _metadata,
      })
      ..send({
        'type': 'output',
        'data': {
          'jsonrpc': '2.0',
          'method': kAcpBridgeSessionSetupMethod,
          'params': {
            'sessionId': FakeHistoryHost.sessionId,
            'configOptions': <Object?>[],
          },
        },
      });
    if (fresh) {
      final turns = hello['tailBytes'] == null ? longTail : shortTail;
      final start = _transcript.length - 3 * turns;
      final tail = _transcript.skip(start < 0 ? 0 : start).toList();
      for (final (index, update) in tail.indexed) {
        if (index == tail.length ~/ 2) await tailGate?.future;
        channel.send({'type': 'pending', 'data': _notification(update)});
      }
      for (final sequence in pending.values) {
        channel.send({'type': 'pending', 'data': _published[sequence - 1]});
      }
      // Another connection has taken its place.
      if (!identical(channel, this.channel)) return;
      channel.send({
        'type': 'replay_end',
        'replayMode': 'pending',
        if (lossy)
          ...{}
        else if (start > 0)
          'earlierSessions': [FakeHistoryHost.sessionId]
        else
          'wholeSessions': [FakeHistoryHost.sessionId],
      });
    }
    _attaching = false;
    final gap = !fresh && last + 1 < _retainedFrom;
    if (gap) channel.send({'type': 'overflow', 'retainedFrom': _retainedFrom});
    final from = fresh
        ? published
        : gap
        ? _retainedFrom - 1
        : last;
    for (var sequence = from + 1; sequence <= _published.length; sequence++) {
      _send(sequence);
    }
    _held.forEach(channel.send);
  }

  void _receive(FakeAcpBridgeChannel channel, Map<String, Object?> frame) {
    switch (frame) {
      case {'type': 'hello'}:
        unawaited(_attach(channel, frame));
      case {'type': 'status'}:
        _reply({'type': 'status', 'bridge': _metadata});
      case {'type': 'history', 'data': final Map<String, Object?> request}:
        unawaited(
          history.request(request).then((body) {
            _reply({
              'type': 'history',
              'data': {'ref': request['ref'], 'body': body},
            });
          }),
        );
      case {'type': 'input', 'data': final Map<String, Object?> data}:
        _request(data);
    }
  }

  void _request(Map<String, Object?> request) {
    final id = request['id'];
    final method = request['method'];
    if (id == null) return;
    if (method == null) {
      pending.remove(id);
      return answers.add(request['result']);
    }
    void result(Map<String, Object?> result) =>
        _publish({'jsonrpc': '2.0', 'id': id, 'result': result});
    if (method != 'initialize') asked.add(method as String);
    switch (method) {
      case 'initialize':
        if (version == 2) {
          return result({
            'protocolVersion': 2,
            'info': {'name': '@agentclientprotocol/claude-agent-acp'},
            'capabilities': {
              'session': {
                'load': <String, Object?>{},
                'resume': <String, Object?>{},
              },
            },
          });
        }
        result({
          'protocolVersion': 1,
          'agentCapabilities': {
            'loadSession': true,
            'promptCapabilities': {'image': true},
            'sessionCapabilities': {'resume': <String, Object?>{}},
          },
        });
      case 'session/prompt':
        if (losesPrompts) return;
        turn = id;
        final prompt = (request['params']! as Map)['prompt']! as List;
        prompts.add((prompt.last as Map)['text']! as String);
        final updates = history.addTurn();
        _rest = updates.skip(1).toList();
        if (version == 2) {
          _say([updates.first]);
          result({'messageId': 'id of ${prompts.last}'});
          return _tellState('running');
        }
        // The one that sent it is not told.
        _transcript.add(updates.first);
      default:
        result(const {});
    }
  }

  /// The rows of [timeline], as [FakeHistoryHost.rowsOfTurn] has them.
  static List<String> rows(AcpTimeline timeline) => [
    for (final entry in timeline.entries)
      switch (entry) {
        AcpMessageEntry(:final content) => [
          for (final block in content.whereType<AcpTextContent>()) block.text,
        ].join(),
        AcpToolCallEntry(:final title) => title ?? '',
        _ => '$entry',
      },
  ];

  /// The rows of the turns from [from] up to [to].
  static List<String> turns(int from, int to) => [
    for (var turn = from; turn < to; turn++)
      ...FakeHistoryHost.rowsOfTurn(turn),
  ];
}
