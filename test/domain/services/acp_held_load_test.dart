import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/acp_test_fakes.dart';
import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/recording_diagnostics_logger.dart';
import '../../support/fake_history_host.dart';
import '../../support/memory_settings_service.dart';

const _bridgeIds = [
  '0123456789abcdef0123456789abcdef',
  '123456789abcdef0123456789abcdef0',
];
const _sessionId = FakeHistoryHost.sessionId;
const _limit = AcpSessionManager.defaultHeldReplayBytes;

/// One connection of the app to the bridge.
class _Channel {
  _Channel(
    this.bridgeId,
    void Function(_Channel channel, Map<String, Object?> frame) onFrame,
  ) {
    when(() => session.done).thenAnswer((_) => _done.future);
    when(() => session.stdout).thenAnswer((_) => _stdout.stream);
    when(() => session.stderr).thenAnswer((_) => const Stream.empty());
    when(() => session.write(any())).thenAnswer((invocation) {
      final bytes = invocation.positionalArguments.single as Uint8List;
      for (final line in const LineSplitter().convert(utf8.decode(bytes))) {
        onFrame(this, jsonDecode(line) as Map<String, Object?>);
      }
    });
    when(session.close).thenAnswer((_) => drop());
  }

  final String bridgeId;
  final session = MockSessionWithChannel();
  final _done = Completer<void>();
  final _stdout = StreamController<Uint8List>();

  bool get isOpen => !_done.isCompleted;

  void send(Map<String, Object?> frame) {
    if (!isOpen) return;
    _stdout.add(
      utf8.encode(
        '${jsonEncode({'version': 1, 'bridgeId': bridgeId, ...frame})}\n',
      ),
    );
  }

  void drop() {
    if (!isOpen) return;
    _done.complete();
    unawaited(_stdout.close());
  }
}

/// A bridge that the app has just started for a saved chat, with an agent that
/// replays the chat when it is asked to load it. It does what the helper does
/// in `acp_held_load.go`.
class _Host {
  _Host({
    int turns = 60,
    this.holdsLoads = true,
    this.tellsAccount = false,
    int outputLength = 0,
  }) {
    for (var turn = 0; turn < turns; turn++) {
      final updates = history.addTurn();
      updates[1]['content'] = [
        if (outputLength > 0)
          {
            'type': 'content',
            'content': {'type': 'text', 'text': 'x' * outputLength},
          },
      ];
      _updates.addAll(updates);
    }
    when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          if (refusedAttaches > 0) {
            refusedAttaches--;
            throw StateError('no route to the host');
          }
          return (channel = _Channel(bridgeId, _receive)).session;
        });
  }

  static const tailTurns = 10;

  final client = MockSshClient();
  final bool holdsLoads;

  /// Whether the app asks the agent about the account when it connects.
  final bool tellsAccount;
  final history = FakeHistoryHost(turns: 0);
  final _updates = <Map<String, Object?>>[];

  /// What the bridge published, by sequence from 1.
  final _published = <Map<String, Object?>>[];
  late _Channel channel;

  /// The last sequence the app had, at each attach.
  final attaches = <int>[];

  /// The replay that each attach asked for.
  final replayModes = <Object?>[];

  /// Whether the end of the chat would leave out something that came after the
  /// load.
  bool endMissesSome = false;

  /// The limit that came with each load.
  final loads = <Object?>[];
  final prompts = <String>[];

  /// How often the agent was put in another mode.
  int modes = 0;
  Object? _loadId;
  int? _heldFrom;

  /// Whether the agent has the chat open, and the bridge all of it.
  bool _hasChat = false;

  int _bridge = -1;
  String get bridgeId => _bridgeIds[_bridge];

  /// Starts a bridge with a new agent.
  String start() {
    _bridge++;
    _published.clear();
    _hasChat = false;
    return bridgeId;
  }

  /// Goes on with the chat.
  void addTurn() {
    final updates = history.addTurn();
    _updates.addAll(updates);
    updates.map(_notification).forEach(_publish);
  }

  /// Drops all of the chat but the last update, for want of room.
  void forget() => _hasChat = false;

  /// How many of the first messages of a held load the bridge has no room for.
  int evicted = 0;

  /// Has the agent ask for a permission.
  void ask() => _publish({
    'jsonrpc': '2.0',
    'id': 'ask',
    'method': 'session/request_permission',
    'params': {
      'sessionId': _sessionId,
      'toolCall': {'toolCallId': 'asked', 'title': 'Asked'},
      'options': [
        {'optionId': 'yes', 'name': 'Yes', 'kind': 'allow_once'},
      ],
    },
  });

  /// What the agent was asked about the account and has not answered.
  final accountQuestions = <Object>[];

  /// Has the agent answer that. The helper keeps the answers for a view that
  /// does not get all that is published.
  void answerAccount() {
    for (final id in accountQuestions) {
      final data = {
        'jsonrpc': '2.0',
        'id': id,
        'result': {'state': 'authenticated'},
      };
      if (_heldFrom != null || _attaching) _asides.add(data);
      _publish(data);
    }
    accountQuestions.clear();
  }

  final _asides = <Map<String, Object?>>[];
  bool _attaching = false;

  /// How many of the next attaches fail.
  int refusedAttaches = 0;

  /// Holds back the end of each fresh attach until it completes.
  Completer<void>? tailGate;

  /// Holds back only what says that a fresh attach is over.
  Completer<void>? endGate;

  /// What the agent sends of [_updates], in the way of the ACP.
  Map<String, Object?> _notification(Map<String, Object?> update) => {
    'jsonrpc': '2.0',
    'method': 'session/update',
    'params': {'sessionId': _sessionId, 'update': update},
  };

  void _send(int sequence) => channel.send({
    'type': 'output',
    'sequence': sequence,
    'data': _published[sequence - 1],
  });

  void _publish(Map<String, Object?> data) {
    _published.add(data);
    if (_heldFrom == null && !_attaching) _send(_published.length);
  }

  bool get isLoading => _loadId != null;

  /// Says that the held load goes on.
  void tell() => channel.send({'type': 'hold', 'held': _limit});

  /// Sends all of a held load after all.
  void release(String reason) {
    final from = _heldFrom!;
    _heldFrom = null;
    channel.send({'type': 'hold', 'state': reason, 'held': _limit});
    for (var sequence = from; sequence <= _published.length; sequence++) {
      _send(sequence);
    }
  }

  /// The settings of the chat.
  Map<String, Object?> settings = {'configOptions': <Object?>[]};

  /// Those of chats that other devices have open on the bridge.
  final otherSettings = <String, Map<String, Object?>>{};

  /// Has the agent answer the load.
  void answer() {
    final data = {'jsonrpc': '2.0', 'id': _loadId, 'result': settings};
    _loadId = null;
    _hasChat = true;
    if (_heldFrom == null) return _publish(data);
    _published.add(data);
    channel.send({'type': 'output', 'held': _limit + 1, 'data': data});
  }

  Map<String, Object?> get _metadata => {
    'id': bridgeId,
    'providerId': AcpBuiltinProviderIds.copilotCli,
    'cwd': '/repo',
    'provider': 'Copilot CLI',
    'commandHash': 'a' * 64,
    'state': 'running',
    'clientCount': 1,
    'pendingRequestCount': 0,
    'inFlightTurnCount': 0,
    'lastActivityUnix': 1700000000,
    'startedAtUnix': 1699999990,
    'nextSequence': _published.length,
  };

  Future<void> _attach(_Channel channel, Map<String, Object?> hello) async {
    final last = hello['lastAck'] as int? ?? 0;
    final mode = hello['replayMode'];
    final fresh = last == 0 || mode == 'held' && !endMissesSome;
    attaches.add(last);
    replayModes.add(mode);
    _heldFrom = null;
    _attaching = fresh;
    if (!fresh) _asides.clear();
    final published = _published.length;
    channel.send({
      'type': 'hello',
      'clientId': 'fedcba9876543210fedcba9876543210',
      'canSend': true,
      if (isLoading || _hasChat) 'openSessions': [_sessionId],
      if (fresh) 'replayMode': 'pending',
      'capabilities': [
        'transcript_tail',
        monkeyMuxAcpHistoryPagesCapability,
        if (holdsLoads) monkeyMuxAcpHeldLoadCapability,
      ],
      'bridge': _metadata,
    });
    final loaded = _hasChat;
    if (loaded) {
      for (final MapEntry(key: sessionId, value: settings) in {
        _sessionId: settings,
        ...otherSettings,
      }.entries) {
        channel.send({
          'type': 'output',
          'data': {
            'jsonrpc': '2.0',
            'method': kAcpBridgeSessionSetupMethod,
            'params': {'sessionId': sessionId, ...settings},
          },
        });
      }
    }
    if (!fresh) {
      if (!isLoading && !_hasChat) {
        channel.send({'type': 'overflow', 'retainedFrom': _published.length});
        return _send(_published.length);
      }
      if (evicted > 0) {
        channel.send({'type': 'overflow', 'retainedFrom': last + evicted + 1});
      }
      for (var next = last + evicted + 1; next <= _published.length; next++) {
        _send(next);
      }
      evicted = 0;
      return;
    }
    final tail = loaded
        ? _updates.skip(_updates.length - 3 * tailTurns).toList()
        : const <Map<String, Object?>>[];
    for (final (index, update) in tail.indexed) {
      if (index == tail.length ~/ 2) await tailGate?.future;
      channel.send({'type': 'pending', 'data': _notification(update)});
    }
    for (final data in _asides) {
      channel.send({'type': 'output', 'data': data});
    }
    await endGate?.future;
    if (!channel.isOpen) return;
    channel.send({
      'type': 'replay_end',
      'replayMode': 'pending',
      if (loaded) 'earlierSessions': [_sessionId],
    });
    _attaching = false;
    for (var next = published + 1; next <= _published.length; next++) {
      _send(next);
    }
  }

  void _receive(_Channel channel, Map<String, Object?> frame) {
    switch (frame) {
      case {'type': 'hello'}:
        unawaited(_attach(channel, frame));
      case {'type': 'status'}:
        channel.send({'type': 'status', 'bridge': _metadata});
      case {'type': 'input', 'data': final Map<String, Object?> data}:
        _request(data, frame['holdReplay']);
    }
  }

  void _request(Map<String, Object?> request, Object? hold) {
    final id = request['id'];
    if (id == null) return;
    void result(Map<String, Object?> result) =>
        _publish({'jsonrpc': '2.0', 'id': id, 'result': result});
    switch (request['method']) {
      case 'initialize':
        result({
          'protocolVersion': 1,
          'agentCapabilities': {
            'loadSession': true,
            if (tellsAccount) 'auth': {'status': <String, Object?>{}},
          },
        });
      case 'auth/status' || 'quota/status':
        accountQuestions.add(id);
      case 'session/load':
        loads.add(hold);
        _loadId = id;
        if (hold != null) _heldFrom = _published.length + 1;
        for (final update in _updates) {
          _publish(_notification(update));
        }
      case 'session/prompt':
        final prompt = (request['params']! as Map)['prompt']! as List;
        prompts.add((prompt.single as Map)['text']! as String);
        _publish(
          _notification({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'reply-${prompts.length}',
            'content': {'type': 'text', 'text': 'Reply to ${prompts.last}'},
          }),
        );
        result({'stopReason': 'end_turn'});
      case 'session/set_mode':
        modes++;
        result(const {});
      default:
        result(const {});
    }
  }
}

class _Connector extends FakeAcpBridgeConnector {
  _Connector(this._host, DiagnosticsLogger diagnostics) {
    final session = SshSession(
      connectionId: 1,
      hostId: 1,
      client: _host.client,
      config: const SshConnectionConfig(
        hostname: 'example.com',
        port: 22,
        username: 'demo',
      ),
    );
    _real = MonkeyMuxAcpBridgeConnector(
      bridgeService: MonkeyMuxAcpBridgeService(
        installer: _Installer(),
        diagnostics: diagnostics,
      ),
      sessionResolver: (_) async => session,
    );
  }

  final _Host _host;
  late final MonkeyMuxAcpBridgeConnector _real;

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
    final bridgeId = _host.start();
    availableBridges.add(bridgeId);
    return MonkeyMuxAcpBridgeStartResult(bridgeId: bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) => _real.connect(
    hostId: hostId,
    bridgeId: bridgeId,
    providerId: providerId,
    lastAcknowledgedSequence: lastAcknowledgedSequence,
    takeOver: takeOver,
  );
}

class _Installer extends MonkeyMuxInstallerService {
  _Installer()
    : super(
        manifestFuture: Future.value(
          const MonkeyMuxManifest(version: 'test', entries: []),
        ),
        remoteFileService: const RemoteFileService(),
      );

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async => const MonkeyMuxInstallation(
    executablePath: '/helper',
    platform: 'linux-amd64',
    version: 'test',
  );
}

void main() {
  setUpAll(() => registerFallbackValue(Uint8List(0)));

  late AcpSessionManager manager;
  late RecordingDiagnosticsLogger diagnostics;
  setUp(() => diagnostics = RecordingDiagnosticsLogger());

  /// What the log says of held loads.
  List<(Object?, Object?)> logged() => [
    for (final event in diagnostics.events)
      if (event.message == 'held_load')
        (event.fields['outcome'], event.fields['replayBytes']),
  ];

  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('nothing came of it');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  AcpSessionManager managerOf(_Host host, {int heldReplayBytes = _limit}) {
    final manager = AcpSessionManager(
      connector: _Connector(host, diagnostics),
      recentSessions: AcpRecentSessionsService(MemorySettingsService()),
      isProUnlocked: () => true,
      heldReplayBytes: heldReplayBytes,
    );
    addTearDown(manager.dispose);
    return manager;
  }

  /// Opens the saved chat of [host], and returns once the agent was asked.
  Future<({Future<AcpSessionLaunchResult> opened, AcpSessionKey key})> open(
    _Host host, {
    int heldReplayBytes = _limit,
    void Function(AcpSessionKey key)? onPublished,
  }) async {
    manager = managerOf(host, heldReplayBytes: heldReplayBytes);
    AcpSessionKey? published;
    final opened = manager.resumeProviderSession(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.copilotCli,
      acpSessionId: _sessionId,
      cwd: '/repo',
      onSessionPublished: (key) {
        published = key;
        onPublished?.call(key);
      },
    );
    await until(() => host.isLoading && published != null);
    return (opened: opened, key: published!);
  }

  AcpSessionState stateOf(AcpSessionKey key) =>
      manager.state.byKeyValue(key.value)!;

  List<String> rows(AcpTimeline timeline) => [
    for (final entry in timeline.entries)
      switch (entry) {
        AcpMessageEntry(:final content) => [
          for (final block in content.whereType<AcpTextContent>()) block.text,
        ].join(),
        AcpToolCallEntry(:final title) => title ?? '',
        _ => '$entry',
      },
  ];

  List<String> turns(int from, int to) => [
    for (var turn = from; turn < to; turn++)
      ...FakeHistoryHost.rowsOfTurn(turn),
  ];

  void expectTail(AcpSessionKey key, {List<String> then = const []}) {
    final state = stateOf(key);
    expect(rows(state.timeline), [...turns(50, 60), ...then]);
    expect(state.earlierMessages, AcpEarlierMessages.onHost);
    expect(state.status, AcpConnectionStatus.ready);
  }

  void expectWhole(
    AcpSessionKey key, {
    int turnCount = 60,
    List<String> then = const [],
  }) {
    final state = stateOf(key);
    expect(rows(state.timeline), [...turns(0, turnCount), ...then]);
    expect(state.earlierMessages, AcpEarlierMessages.none);
    expect(state.status, AcpConnectionStatus.ready);
  }

  test('a long chat opens with its end', () async {
    final host = _Host();
    final (:opened, :key) = await open(host);
    expect(host.loads, [_limit]);
    host
      ..tell()
      ..tell()
      ..answer();
    expect(await opened, isA<AcpSessionLaunchStarted>());
    expectTail(key);
    // The first attach was before the load.
    expect(host.replayModes, ['adaptive', 'held']);
    expect(host.attaches.last, greaterThan(0));
    expect(host.loads, hasLength(1));
    expect(logged(), [('long', _limit + 1)]);
  });

  test('a chat that the bridge sends after all opens as ever', () async {
    final host = _Host();
    final (:opened, :key) = await open(host);
    host
      ..release('short')
      ..answer();
    expect(await opened, isA<AcpSessionLaunchStarted>());
    expectWhole(key);
    expect(host.attaches, [0]);
    expect(logged(), [('short', _limit)]);
  });

  group('a chat that the bridge has to send but no longer has all of', () {
    /// Opens it, has the agent ask something, and answers the load.
    Future<({Future<AcpSessionLaunchResult> opened, AcpSessionKey key})>
    openAndAsk(_Host host) async {
      final chat = await open(host);
      host
        ..evicted = 30
        ..ask()
        ..channel.drop();
      await until(() => stateOf(chat.key).pendingPermissions.isNotEmpty);
      host.answer();
      return chat;
    }

    test('opens with its end if it is long', () async {
      final host = _Host(outputLength: 60 * 1000);
      final (:opened, :key) = await openAndAsk(host);
      expect(await opened, isA<AcpSessionLaunchStarted>());
      final state = stateOf(key);
      expect(rows(state.timeline).take(30 * 3), turns(10, 60).take(30 * 3));
      expect(state.earlierMessages, AcpEarlierMessages.onHost);
      expect(state.status, AcpConnectionStatus.ready);
      expect(state.pendingPermissions, hasLength(1));
      expect(host.loads, hasLength(1));
    });

    test('is loaded again if it is short', () async {
      final host = _Host();
      final (:opened, :key) = await openAndAsk(host);
      await until(() => host.loads.length == 2);
      expect(host.loads, [_limit, null]);
      host.answer();
      expect(await opened, isA<AcpSessionLaunchStarted>());
      await until(() => rows(stateOf(key).timeline).length >= 60 * 3);
      expect(rows(stateOf(key).timeline).take(60 * 3), turns(0, 60));
      expect(stateOf(key).earlierMessages, AcpEarlierMessages.none);
      expect(stateOf(key).pendingPermissions, hasLength(1));
    });
  });

  test('settings that change after the answer are kept', () async {
    Map<String, Object?> mode(String current) => {
      'modes': {
        'currentModeId': current,
        'availableModes': [
          for (final id in ['ask', 'plan']) {'id': id, 'name': id},
        ],
      },
    };
    final host = _Host()..settings = mode('ask');
    final (:opened, :key) = await open(host);
    host
      ..refusedAttaches = 1
      ..answer();
    await until(() => host.refusedAttaches == 0);
    // Another device does that.
    host
      ..settings = mode('plan')
      ..otherSettings['other'] = mode('ask');
    await opened;
    expectTail(key);
    expect(stateOf(key).modeState?.currentModeId, 'plan');
  });

  test('either way the chat is seen to open once, in the same steps', () async {
    Future<List<Object?>> steps({required bool long}) async {
      final host = _Host();
      final seen = <Object?>[];
      final (:opened, :key) = await open(host);
      final watching = manager.states.listen((all) {
        final state = all.byKeyValue(key.value);
        final step = (
          state?.status,
          state?.attached,
          state?.error,
          // Nothing shows until all of it does.
          state?.timeline.isEmpty,
        );
        if (seen.isEmpty || seen.last != step) seen.add(step);
      });
      if (!long) host.release('short');
      host.answer();
      await opened;
      await pumpEventQueue();
      await watching.cancel();
      expect(host.attaches, hasLength(long ? 2 : 1));
      return seen;
    }

    final short = await steps(long: false);
    expect(short.first, isNot(short.last));
    expect(await steps(long: true), short);
  });

  test('a restart, which keeps the reader in place, loads all of it', () async {
    final host = _Host();
    final (:opened, :key) = await open(host);
    host.answer();
    await opened;
    final restarted = manager.restartSession(key);
    await until(() => host.loads.length == 2);
    expect(host.loads, [_limit, null]);
    host.answer();
    final again = await restarted as AcpSessionLaunchStarted;
    expectWhole(again.key);
  });

  test('a chat with a gap, which shows messages, loads all of it', () async {
    final host = _Host();
    final (:opened, :key) = await open(host);
    host
      ..release('short')
      ..answer();
    await opened;
    expectWhole(key);
    host
      ..channel.drop()
      ..addTurn()
      ..forget();
    await until(() => host.loads.length == 2);
    expect(host.loads, [_limit, null]);
    host.answer();
    await until(() => rows(stateOf(key).timeline).length == 61 * 3);
    expectWhole(key, turnCount: 61);
  });

  test('an answer beside that of a held load comes once', () async {
    final host = _Host();
    final bridge = _Connector(host, diagnostics).connect(
      hostId: 1,
      bridgeId: host.start(),
      providerId: AcpBuiltinProviderIds.copilotCli,
    );
    addTearDown(bridge.close);
    var updates = 0;
    final listening = bridge.client.updates.listen((_) => updates++);
    addTearDown(listening.cancel);
    Future<void> load(String sessionId) =>
        bridge.client.loadSession(sessionId: sessionId, cwd: '/repo');

    bridge.holdNextLoad(_sessionId, limitBytes: _limit);
    final other = load('other');
    await until(() => host.isLoading);
    host.answer();
    await other;
    // It was for another chat.
    expect(host.loads, [null]);
    await pumpEventQueue();
    updates = 0;

    final loaded = load(_sessionId);
    await until(() => host.isLoading);
    expect(host.loads, [null, _limit]);
    // The two cross each other.
    final mode = bridge.client.setMode(sessionId: _sessionId, modeId: 'plan');
    await until(() => host.modes == 1);
    host.answer();
    await (loaded, mode).wait;
    await pumpEventQueue();
    expect(host.attaches.first, 0);
    expect(host.attaches.last, greaterThan(0));
    expect(updates, 60 * 3);
    expect(bridge.leftEarlierMessages(_sessionId), isFalse);
    expect(logged(), [('request', _limit + 1)]);
  });

  group('what the app asks about the account beside a held load', () {
    /// Connects to [host], whose agent is ready for the load.
    Future<AcpBridgeSession> connect(_Host host) async {
      final bridge = _Connector(host, diagnostics).connect(
        hostId: 1,
        bridgeId: host.start(),
        providerId: AcpBuiltinProviderIds.copilotCli,
      );
      await bridge.client.setMode(sessionId: _sessionId, modeId: 'plan');
      return bridge;
    }

    /// Loads the chat with a question before the load and one during it. The
    /// agent answers them when [answered] says, and the second attach is lost
    /// just before it is over if [drops].
    Future<void> check(String answered, {bool drops = false}) async {
      final host = _Host();
      final bridge = await connect(host);
      addTearDown(bridge.close);
      var updates = 0;
      var answers = 0;
      final again = <Object?>[];
      final listening = [
        bridge.client.updates.listen((_) => updates++),
        bridge.client.connection.unclaimedResponses.listen(again.add),
      ];
      addTearDown(() => listening.map((each) => each.cancel()).wait);
      Future<void> ask(String method) => bridge.client.connection
          .request(method, params: const <String, Object?>{})
          .then((_) => answers++);
      void now(String when) {
        if (when == answered) host.answerAccount();
      }

      bridge.holdNextLoad(_sessionId, limitBytes: _limit);
      final auth = ask('auth/status');
      final loaded = bridge.client.loadSession(
        sessionId: _sessionId,
        cwd: '/repo',
      );
      await until(() => host.isLoading);
      final quota = ask('quota/status');
      await until(() => host.accountQuestions.length == 2);
      now('while it is held');
      if (drops) host.endGate = Completer();
      host.answer();
      now('after the load');
      if (drops) {
        await until(() => host.attaches.length == 2);
        now('during the attach');
        await pumpEventQueue();
        expect(answers, 0);
        host
          ..endGate = null
          ..channel.drop();
      }
      await loaded;
      now('later');
      await (auth, quota).wait;
      await pumpEventQueue();
      expect(host.loads, [_limit]);
      expect(host.replayModes, ['adaptive', 'held', if (drops) 'held']);
      expect(answers, 2);
      expect(again, isEmpty);
      expect(updates, _Host.tailTurns * 3);
      expect(bridge.leftEarlierMessages(_sessionId), isTrue);
      expect(logged(), [('long', _limit + 1)]);
    }

    for (final answered in ['while it is held', 'after the load', 'later']) {
      test('is answered once, $answered', () => check(answered));
    }
    for (final answered in [
      'while it is held',
      'after the load',
      'during the attach',
      'later',
    ]) {
      test(
        'is answered once, $answered, over a connection that drops',
        () => check(answered, drops: true),
      );
    }

    test('ends as ever without an answer', () async {
      final host = _Host();
      final time = FakeAsync();
      // The end of a stream comes from the real event loop.
      Future<void> pass(Duration step, bool Function() condition) async {
        for (var steps = 0; steps < 60 && !condition(); steps++) {
          await pumpEventQueue();
          time.elapse(step);
        }
      }

      late AcpBridgeSession bridge;
      var loaded = false;
      final outcomes = <Object?>[];
      time.run((_) {
        unawaited(() async {
          bridge = (await connect(host))
            ..holdNextLoad(_sessionId, limitBytes: _limit);
          unawaited(
            bridge.client.connection
                .request(
                  'auth/status',
                  params: const <String, Object?>{},
                  timeout: const Duration(seconds: 1),
                )
                .then(outcomes.add, onError: outcomes.add),
          );
          await bridge.client.loadSession(sessionId: _sessionId, cwd: '/repo');
          loaded = true;
        }());
      });
      await pass(Duration.zero, () => host.isLoading);
      time.run((_) => host.answer());
      await pass(Duration.zero, () => loaded);
      expect(loaded, isTrue);
      expect(host.replayModes, ['adaptive', 'held']);
      expect(host.accountQuestions, hasLength(1));
      expect(outcomes, isEmpty);
      // It can wait for the end of the conversation first.
      await pass(const Duration(seconds: 1), () => outcomes.isNotEmpty);
      expect(outcomes, [isA<AcpRequestTimeoutException>()]);

      var closed = false;
      time.run((_) {
        unawaited(bridge.close().whenComplete(() => closed = true));
      });
      await pass(Duration.zero, () => closed);
      expect(closed, isTrue);
    });

    test('shows in a chat that opened with its end', () async {
      final host = _Host(tellsAccount: true);
      final (:opened, :key) = await open(host);
      expect(host.accountQuestions, hasLength(1));
      host.answer();
      await opened;
      expectTail(key);
      expect(stateOf(key).authStatus, isNull);
      host.answerAccount();
      await until(() => stateOf(key).authStatus != null);
      expect(stateOf(key).authStatus!.state, AcpAuthState.authenticated);
    });
  });

  test('without the limit, or with an older helper, nothing is held', () async {
    for (final (host, limit) in [(_Host(), 0), (_Host(holdsLoads: false), 1)]) {
      final (:opened, :key) = await open(host, heldReplayBytes: limit);
      expect(host.loads, [null]);
      host.answer();
      expect(await opened, isA<AcpSessionLaunchStarted>());
      expectWhole(key);
      expect(host.attaches, [0]);
    }
  });

  test('nothing is held of a chat that has a prompt waiting', () async {
    final host = _Host();
    final (:opened, :key) = await open(
      host,
      onPublished: (key) =>
          manager.prompt(key, const [AcpTextContent('Hello')]).ignore(),
    );
    expect(host.loads, [null]);
    host.answer();
    await opened;
    await until(() => host.prompts.isNotEmpty);
    expect(stateOf(key).earlierMessages, AcpEarlierMessages.none);
  });

  test('nothing is held from a connection that two chats use', () async {
    final host = _Host();
    final (:opened, :key) = await open(host);
    host.answer();
    await opened;
    // The first chat stays open until the second one has loaded.
    final other = manager.resumeSessionInPlace(key, acpSessionId: 'other');
    await until(() => host.loads.length == 2);
    expect(host.loads, [_limit, null]);
    host.answer();
    expect(await other, isA<AcpSessionLaunchStarted>());
    expect(host.replayModes, ['adaptive', 'held']);
  });

  group('a prompt that waits goes out once, and nothing shows twice', () {
    const then = ['Hello', 'Reply to Hello'];

    Future<({Future<AcpSessionLaunchResult> opened, AcpSessionKey key})>
    openAndAsk(_Host host) async {
      final chat = await open(host);
      manager.prompt(chat.key, const [AcpTextContent('Hello')]).ignore();
      await pumpEventQueue();
      expect(host.prompts, isEmpty);
      return chat;
    }

    Future<void> expectAnswered(_Host host, AcpSessionKey key) async {
      await until(
        () =>
            host.prompts.isNotEmpty &&
            stateOf(key).promptStatus == AcpPromptStatus.idle,
      );
      await pumpEventQueue();
      expect(host.prompts, ['Hello']);
      expect(host.loads, hasLength(1));
    }

    test('without trouble', () async {
      final host = _Host();
      final (:opened, :key) = await openAndAsk(host);
      host.answer();
      await opened;
      await expectAnswered(host, key);
      expectTail(key, then: then);
    });

    test('when the connection drops while the load is held', () async {
      final host = _Host();
      final (:opened, :key) = await openAndAsk(host);
      host.channel.drop();
      await until(() => host.attaches.length == 2);
      expect(host.attaches.last, greaterThan(0));
      host.answer();
      await opened;
      await expectAnswered(host, key);
      expectWhole(key, then: then);
    });

    test('when the connection drops between answer and attach', () async {
      final host = _Host();
      final (:opened, :key) = await openAndAsk(host);
      host
        ..refusedAttaches = 2
        ..answer();
      await opened;
      expect(host.refusedAttaches, 0);
      await expectAnswered(host, key);
      expectTail(key, then: then);
    });

    test('when the connection takes the answer with it', () async {
      final host = _Host();
      final (:opened, :key) = await openAndAsk(host);
      host
        ..answer()
        ..channel.drop();
      await opened;
      await expectAnswered(host, key);
      expect(host.attaches.last, greaterThan(0));
      expectWhole(key, then: then);
    });

    test('when the connection drops during the end of the chat', () async {
      final host = _Host()..tailGate = Completer();
      final (:opened, :key) = await openAndAsk(host);
      host.answer();
      await until(() => host.attaches.length == 2);
      await pumpEventQueue();
      host
        ..tailGate = null
        ..channel.drop();
      await opened;
      await expectAnswered(host, key);
      expect(host.replayModes, ['adaptive', 'held', 'held']);
      expectTail(key, then: then);
    });

    test('when the end of the chat would leave something out', () async {
      final host = _Host()..endMissesSome = true;
      final (:opened, :key) = await openAndAsk(host);
      host.answer();
      await opened;
      await expectAnswered(host, key);
      expectWhole(key, then: then);
      // From then on it is a chat like any other.
      host
        ..endMissesSome = false
        ..channel.drop();
      await until(
        () =>
            host.attaches.length == 3 &&
            stateOf(key).status == AcpConnectionStatus.ready,
      );
      await pumpEventQueue();
      expect(host.replayModes, ['adaptive', 'held', null]);
      expectWhole(key, then: then);
    });

    test('when it would only by the second attach', () async {
      final host = _Host()..tailGate = Completer();
      final (:opened, :key) = await openAndAsk(host);
      host.answer();
      await until(() => host.attaches.length == 2);
      await pumpEventQueue();
      host
        ..endMissesSome = true
        ..channel.drop();
      await opened;
      await expectAnswered(host, key);
      expect(host.replayModes, ['adaptive', 'held', 'held']);
      expectWhole(key, then: then);
    });
  });

  group('a chat left', () {
    /// Leaves the chat and opens it again, on the bridge that still runs.
    Future<AcpSessionKey> openAgain(_Host host, AcpSessionKey key) async {
      final again = await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        bridgeId: host.bridgeId,
        acpSessionId: _sessionId,
        cwd: '/repo',
      );
      return (again as AcpSessionLaunchStarted).key;
    }

    Future<void> expectOneChat(_Host host, AcpSessionKey key) async {
      await until(() => stateOf(key).status == AcpConnectionStatus.ready);
      expectTail(key);
      expect(manager.state.sessions, hasLength(1));
      expect(host.loads, hasLength(1));
      expect(host.prompts, isEmpty);
    }

    // It is left once it has opened, as ever.
    test('while its load is held opens again', () async {
      final host = _Host();
      final (:opened, :key) = await open(host);
      final left = manager.detachSession(key);
      await pumpEventQueue();
      host.answer();
      await opened;
      await left;
      await expectOneChat(host, await openAgain(host, key));
    });

    test('between answer and attach opens again', () async {
      final host = _Host();
      final (:opened, :key) = await open(host);
      host
        ..refusedAttaches = 1
        ..answer();
      await until(() => host.refusedAttaches == 0);
      final left = manager.detachSession(key);
      await opened;
      await left;
      await expectOneChat(host, await openAgain(host, key));
    });

    test('during the end of the chat opens again', () async {
      final host = _Host()..tailGate = Completer();
      final (:opened, :key) = await open(host);
      host.answer();
      await until(() => host.attaches.length == 2);
      await pumpEventQueue();
      final left = manager.detachSession(key);
      await pumpEventQueue();
      host.tailGate!.complete();
      host.tailGate = null;
      await opened;
      await left;
      await expectOneChat(host, await openAgain(host, key));
    });
  });
}
