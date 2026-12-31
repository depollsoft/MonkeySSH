// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_writer_lease.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_device_label.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mocks.dart';

const _bridgeId = '0123456789abcdef0123456789abcdef';
const _clientId = 'fedcba9876543210fedcba9876543210';
const _token = 'test-process-token-0001';
final _now = DateTime(2026, 10, 9, 12);

final class _FakeInstaller extends MonkeyMuxInstallerService {
  _FakeInstaller()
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

/// One SSH exec channel running `monkeymux acp connect`.
final class _Channel extends Fake implements SSHSession {
  _Channel(this.onFrame);

  final void Function(_Channel channel, Map<String, Object?> frame) onFrame;
  final _stdout = StreamController<Uint8List>();
  final frames = <Map<String, Object?>>[];
  bool closed = false;
  final _done = Completer<void>();

  @override
  Future<void> get done => _done.future;

  @override
  Stream<Uint8List> get stdout => _stdout.stream;

  @override
  Stream<Uint8List> get stderr => const Stream.empty();

  @override
  void write(Uint8List data) {
    final frame = (jsonDecode(utf8.decode(data).trim()) as Map)
        .cast<String, Object?>();
    frames.add(frame);
    onFrame(this, frame);
  }

  @override
  void close() {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }

  void send(Map<String, Object?> message) => _stdout.add(
    Uint8List.fromList(
      utf8.encode('${jsonEncode({'version': 1, ...message})}\n'),
    ),
  );

  Future<void> remoteClose() {
    if (!_done.isCompleted) _done.complete();
    return _stdout.close();
  }

  Iterable<String?> get types =>
      frames.map((frame) => frame['type'] as String?);
}

Map<String, Object?> _metadata() => {
  'id': _bridgeId,
  'provider': 'Copilot CLI',
  'commandHash': 'a' * 64,
  'state': 'running',
  'clientCount': 1,
  'pendingRequestCount': 0,
  'inFlightTurnCount': 0,
  'lastActivityUnix': 1700000000,
  'startedAtUnix': 1699999990,
  'nextSequence': 0,
};

Map<String, Object?> _hello({
  required bool canSend,
  bool leaseAware = true,
  Map<String, Object?>? writer,
}) => {
  'type': 'hello',
  'bridgeId': _bridgeId,
  'clientId': _clientId,
  'canSend': canSend,
  'bridge': _metadata(),
  if (leaseAware) 'capabilities': ['writer_lease'],
  'writer': ?writer,
};

/// Opens a transport whose channels answer each hello with [answer].
({MonkeyMuxAcpTransport transport, List<_Channel> channels}) _open({
  required void Function(_Channel channel, Map<String, Object?> hello) answer,
  void Function(_Channel channel, Map<String, Object?> frame)? onOther,
  bool takeOver = false,
  List<Duration> reconnectBackoff = const [Duration.zero],
  Duration heartbeatInterval = const Duration(seconds: 30),
  int lastAcknowledgedSequence = 0,
}) {
  final channels = <_Channel>[];
  final client = MockSshClient();
  when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
  when(() => client.execute(any(), pty: any(named: 'pty')))
      .thenAnswer((_) async {
        final channel = _Channel((channel, frame) {
          if (frame['type'] == 'hello') {
            answer(channel, frame);
          } else {
            onOther?.call(channel, frame);
          }
        });
        channels.add(channel);
        return channel;
      });
  final session = SshSession(
    connectionId: 1,
    hostId: 7,
    client: client,
    config: const SshConnectionConfig(
      hostname: 'example.com',
      port: 22,
      username: 'demo',
    ),
  );
  final transport =
      MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(),
        diagnostics: const NoopDiagnosticsLogger(),
        deviceLabel: 'iPad',
        clientToken: _token,
      ).connect(
        sessionProvider: () async => session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: reconnectBackoff,
        takeOver: takeOver,
        heartbeatInterval: heartbeatInterval,
        lastAcknowledgedSequence: lastAcknowledgedSequence,
        clock: () => _now,
      );
  addTearDown(transport.close);
  return (transport: transport, channels: channels);
}

/// A bridge that counts the input it takes from each connection, and tells the
/// next one, over a link that can lose input before the connection breaks.
final class _CountingBridge {
  _CountingBridge({this.givesCount = true}) {
    final (:transport, :channels) = _open(answer: _onHello, onOther: _onFrame);
    this.transport = transport;
    this.channels = channels;
    connection = AcpJsonRpcConnection(transport: transport);
    addTearDown(connection.close);
  }

  final bool givesCount;
  late final MonkeyMuxAcpTransport transport;
  late final List<_Channel> channels;
  late final AcpJsonRpcConnection connection;

  /// What the agent got, in order.
  final messages = <Map<String, Object?>>[];

  /// Set while the link swallows what the phone writes.
  bool losing = false;

  /// Set to leave status requests without an answer.
  bool silent = false;

  /// Set when the bridge no longer has all the chat missed.
  bool gap = false;

  /// Runs before a status request is answered: what the chat missed.
  void Function(_Channel channel)? replay;

  /// Runs right after a status request is answered.
  void Function(_Channel channel)? behindStatus;
  final turns = <String>{};
  String state = 'running';
  final _counts = <String, int>{};
  var _sequence = 0;

  String _idOf(_Channel channel) =>
      '${channels.indexOf(channel)}'.padLeft(32, '0');

  Map<String, Object?> get _bridge => {
    ..._metadata(),
    'state': state,
    'nextSequence': _sequence,
    'inFlightTurnCount': turns.length,
  };

  void _onHello(_Channel channel, Map<String, Object?> hello) {
    if (_down) return _late.add(() => _onHello(channel, hello));
    losing = false;
    if (gap) _sequence += 5;
    final id = _idOf(channel);
    _counts[id] = 0;
    channel.send({
      ..._hello(canSend: true),
      'clientId': id,
      'bridge': _bridge,
      'capabilities': ['writer_lease', 'shared_attach', 'shared_queue'],
      if (givesCount)
        'previousAcceptedInputs': ?_counts[hello['previousClientId']],
    });
  }

  void _onFrame(_Channel channel, Map<String, Object?> frame) {
    if (_down) return _late.add(() => _onFrame(channel, frame));
    if (losing) return;
    switch (frame['type']) {
      case 'input':
        final id = _idOf(channel);
        _counts[id] = _counts[id]! + 1;
        messages.add((frame['data']! as Map).cast());
      case 'queue':
        messages.add({'queue': (frame['data']! as Map)['op']});
      case 'status' when !silent:
        if (gap) {
          channel.send({
            'type': 'overflow',
            'bridgeId': _bridgeId,
            'retainedFrom': _sequence,
          });
          _sequence -= 1;
          output({'method': 'session/update'}, to: channel);
          gap = false;
        }
        replay?.call(channel);
        replay = null;
        channel.send({'type': 'status', 'bridge': _bridge});
        final behind = behindStatus;
        behindStatus = null;
        behind?.call(channel);
    }
  }

  void output(Map<String, Object?> data, {_Channel? to}) =>
      (to ?? channels.last).send({
        'type': 'output',
        'bridgeId': _bridgeId,
        'sequence': ++_sequence,
        'data': {'jsonrpc': '2.0', ...data},
      });

  var _down = false;
  final _late = <void Function()>[];

  /// Breaks the connection, and lets the next one through after [during].
  Future<void> breakLink([FutureOr<void> Function()? during]) async {
    final before = channels.length;
    _down = true;
    await channels.last.remoteClose();
    await _waitUntil(() => channels.length > before);
    await during?.call();
    await _settle();
    _down = false;
    for (final frame in [..._late]) {
      frame();
    }
    _late.clear();
    await _settle();
  }

  Future<void> close() => connection.close();

  Future<Object?> prompt(int id, {String session = 'chat'}) => connection
      .request(
        'session/prompt',
        id: id,
        noTimeout: true,
        params: {'sessionId': session, 'prompt': <Object?>[]},
      )
      .then<Object?>((result) => result, onError: (Object error) => error);

  Future<Object?> steer({String method = '_session/steering'}) => connection
      .request(method, params: {'sessionId': 'chat', 'prompt': <Object?>[]})
      .then<Object?>((result) => result, onError: (Object error) => error);

  Future<void> cancel({String session = 'chat'}) =>
      connection.notify('session/cancel', params: {'sessionId': session});

  /// The ids of the prompts and the methods of the rest that the agent got.
  List<Object?> get got => [
    for (final message in messages)
      message['queue'] ??
          (message['method'] == 'session/prompt'
              ? message['id']
              : message['method'] ?? 'answer ${message['id']}'),
  ];
}

const _neverArrived = 'never arrived';
const _maybeArrived = 'maybe arrived';
Object? _fate(Object? outcome) => switch (outcome) {
  AcpRequestLostException(:final maybeDelivered) =>
    maybeDelivered ? _maybeArrived : _neverArrived,
  _ => outcome,
};

/// Long enough for what the transport does without waiting for anything.
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 60));

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition was not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Registers tests from monkeymux_acp_writer_lease_test.dart.
void registerDomainServicesMonkeymuxAcpWriterLeaseTests() {
  group('monkeymux_acp_writer_lease', () {
    tearDown(resetQueuedSshExecsForTesting);

    test('hello offers the lease fields and takes over only once', () async {
      final (:transport, :channels) = _open(
        takeOver: true,
        answer: (channel, _) => channel.send(_hello(canSend: true)),
      );
      await _waitUntil(() => transport.isConnected);

      final hello = channels.single.frames.first;
      expect(hello['capabilities'], [
        'writer_lease',
        'shared_attach',
        'shared_queue',
        'background_work',
        'open_url',
        'session_setup',
        'history_pages',
        'late_pictures',
        'transcript_tail',
      ]);
      expect(hello['deviceLabel'], 'iPad');
      expect(hello['clientToken'], _token);
      expect(hello['takeover'], isTrue);

      // A later reconnect must not take back a lease another device took.
      await channels.single.remoteClose();
      await _waitUntil(() => channels.length == 2 && transport.isConnected);
      expect(channels.last.frames.first.containsKey('takeover'), isFalse);
      expect(channels.last.frames.first['clientToken'], _token);
    });

    test('a take over whose reply was lost is not asked again', () async {
      var attaches = 0;
      final (:transport, :channels) = _open(
        takeOver: true,
        answer: (channel, _) {
          // The bridge acts on the first hello, but its reply never arrives.
          if (++attaches == 1) {
            unawaited(channel.remoteClose());
            return;
          }
          channel.send(
            _hello(
              canSend: false,
              writer: {'label': 'iPhone', 'idleSeconds': 0},
            ),
          );
        },
      );
      final states = <MonkeyMuxAcpTransportState>[];
      transport.states.listen(states.add);

      await _waitUntil(
        () => states.any(
          (state) => state.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        ),
      );
      expect(channels.first.frames.first['takeover'], isTrue);
      // Another device may have taken the chat back since; only a new tap
      // takes it again.
      expect(channels.last.frames.first.containsKey('takeover'), isFalse);
    });

    // What a bridge answers a hello whose policy it could not save.
    const policyNotSaved = {
      'type': 'error',
      'error':
          'failed to update orchestrator MCP policy: rename '
          r'C:\Users\demo\.monkeyssh\run\.monkeymux-identity-1 '
          r'C:\Users\demo\.monkeyssh\run\orchestrator-mcp-policy.json: '
          'Access is denied.',
    };

    test('an attach refused over the shared policy is tried again', () async {
      var attaches = 0;
      final (:transport, :channels) = _open(
        takeOver: true,
        reconnectBackoff: const [Duration.zero, Duration.zero],
        answer: (channel, _) {
          if (++attaches < 3) {
            channel.send(policyNotSaved);
            unawaited(channel.remoteClose());
            return;
          }
          channel.send(_hello(canSend: true));
        },
      );
      final states = <MonkeyMuxAcpTransportState>[];
      transport.states.listen(states.add);
      final errors = <MonkeyMuxAcpBridgeException>[];
      transport.errors.listen(errors.add);
      await _waitUntil(() => transport.isConnected);

      expect(channels, hasLength(3));
      expect(errors, isEmpty);
      expect(
        states.map((state) => state.status),
        isNot(contains(MonkeyMuxAcpTransportStatus.failed)),
      );
      // The bridge refused before it moved the lease, so each hello asks.
      expect(
        channels.map((channel) => channel.frames.first['takeover']),
        everyElement(isTrue),
      );
    });

    test('a policy that is never saved ends the attach', () async {
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(policyNotSaved),
      );
      final error = await transport.errors.first;

      expect(error.kind, MonkeyMuxAcpBridgeErrorKind.sshChannel);
      expect(error.toString(), isNot(contains('demo')));
      expect(channels, hasLength(2));
    });

    test('each hello names the last connection whose hello arrived', () async {
      const firstClient = '11111111111111111111111111111111';
      const lostClient = '22222222222222222222222222222222';
      var attaches = 0;
      final (:transport, :channels) = _open(
        reconnectBackoff: const [Duration.zero, Duration.zero],
        answer: (channel, _) {
          switch (++attaches) {
            case 1:
              channel.send(_hello(canSend: true)..['clientId'] = firstClient);
            case 2:
              // This connection reached the bridge, but its hello was lost.
              unawaited(channel.remoteClose());
            default:
              channel.send(_hello(canSend: true)..['clientId'] = lostClient);
          }
        },
      );
      await _waitUntil(() => transport.isConnected);
      await channels.single.remoteClose();
      await _waitUntil(() => channels.length == 3 && transport.isConnected);

      expect(channels[0].frames.first.containsKey('previousClientId'), isFalse);
      // The bridge reports the count of the connection the app last heard
      // from, never that of one whose hello it never read.
      expect(channels[1].frames.first['previousClientId'], firstClient);
      expect(channels[2].frames.first['previousClientId'], firstClient);
    });

    test('a lease held elsewhere ends the attach without failing', () async {
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(
          _hello(
            canSend: false,
            writer: {'label': 'iPhone', 'idleSeconds': 180},
          ),
        ),
      );
      final errors = <MonkeyMuxAcpBridgeException>[];
      transport.errors.listen(errors.add);
      final states = <MonkeyMuxAcpTransportState>[];
      transport.states.listen(states.add);
      // Queued before the hello, like the session's initialize request.
      await transport.write(
        utf8.encode('{"jsonrpc":"2.0","id":1,"method":"x"}\n'),
      );

      await _waitUntil(
        () => states.any(
          (state) => state.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        ),
      );
      final held = states.last;
      expect(held.status, MonkeyMuxAcpTransportStatus.heldElsewhere);
      expect(held.writer!.label, 'iPhone');
      expect(
        held.writer!.lastActiveAt,
        _now.subtract(const Duration(minutes: 3)),
      );
      expect(held.writer!.leaseLost, isFalse);
      expect(errors, isEmpty);
      await _waitUntil(() => channels.single.closed);
      // The queued input never left this device, and no reconnect follows.
      expect(channels.single.types, ['hello']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(channels, hasLength(1));
      await expectLater(
        transport.write(utf8.encode('{"jsonrpc":"2.0","id":2,"method":"x"}\n')),
        // Nothing left the device, so the connection counts it as not sent.
        throwsA(isA<AcpTransportClosedException>()),
      );
    });

    test(
      'a pending request fails at once when the lease is held elsewhere',
      () async {
        final (:transport, channels: _) = _open(
          answer: (channel, _) => channel.send(
            _hello(
              canSend: false,
              writer: {'label': 'iPhone', 'idleSeconds': 0},
            ),
          ),
        );
        final connection = AcpJsonRpcConnection(transport: transport);
        addTearDown(connection.close);

        await expectLater(
          connection.request('initialize', params: const <String, Object?>{}),
          throwsA(isA<AcpConnectionClosedException>()),
        );
      },
    );

    test('a lease frame tells the writer it lost the lease', () async {
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(_hello(canSend: true)),
      );
      final states = <MonkeyMuxAcpTransportState>[];
      transport.states.listen(states.add);
      final errors = <MonkeyMuxAcpBridgeException>[];
      transport.errors.listen(errors.add);
      await _waitUntil(() => transport.isConnected);

      channels.single
        ..send({
          'type': 'lease',
          'bridgeId': _bridgeId,
          'writer': {'label': 'iPhone', 'idleSeconds': 0},
        })
        // The bridge rejects input that raced the lease move; that is expected.
        ..send({
          'type': 'error',
          'error': 'ACP bridge is attached by another writer',
        });
      await _waitUntil(() => channels.single.closed);

      expect(states.last.status, MonkeyMuxAcpTransportStatus.heldElsewhere);
      expect(states.last.writer!.label, 'iPhone');
      expect(states.last.writer!.leaseLost, isTrue);
      expect(errors, isEmpty);
      await expectLater(
        transport.write(utf8.encode('{"jsonrpc":"2.0","id":3,"method":"x"}\n')),
        // Nothing left the device, so the connection counts it as not sent.
        throwsA(isA<AcpTransportClosedException>()),
      );
      expect(channels.single.types, ['hello']);
    });

    test('a reconnect that finds the lease taken reports it lost', () async {
      var attaches = 0;
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(
          ++attaches == 1
              ? _hello(canSend: true)
              : _hello(
                  canSend: false,
                  writer: {'label': 'iPhone', 'idleSeconds': 5},
                ),
        ),
      );
      final states = <MonkeyMuxAcpTransportState>[];
      transport.states.listen(states.add);
      await _waitUntil(() => transport.isConnected);

      await channels.single.remoteClose();
      await _waitUntil(
        () =>
            states.isNotEmpty &&
            states.last.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
      );
      expect(states.last.writer!.leaseLost, isTrue);
    });

    String prompt(int id, String sessionId) =>
        '{"jsonrpc":"2.0","id":$id,"method":"session/prompt",'
        '"params":{"sessionId":"$sessionId","prompt":[]}}\n';

    test('a lease frame tells which prompts the bridge accepted', () async {
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(_hello(canSend: true)),
      );
      await _waitUntil(() => transport.isConnected);
      await transport.write(utf8.encode(prompt(1, 'kept')));
      await transport.write(utf8.encode(prompt(2, 'dropped')));
      expect(channels.single.types, ['hello', 'input', 'input']);

      // The bridge took the first input, then the lease moved and it dropped
      // the second.
      channels.single.send({
        'type': 'lease',
        'bridgeId': _bridgeId,
        'writer': {'label': 'iPhone', 'idleSeconds': 0},
        'acceptedInputs': 1,
      });
      await _waitUntil(() => channels.single.closed);

      expect(transport.promptDelivery('kept'), AcpInputDelivery.delivered);
      expect(transport.promptDelivery('dropped'), AcpInputDelivery.notSent);
      expect(
        transport.promptDelivery('never-prompted'),
        AcpInputDelivery.notSent,
      );
    });

    test(
      'overlapping prompts on one session settle independently by request ID',
      () async {
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(_hello(canSend: true)),
        );
        await _waitUntil(() => transport.isConnected);
        await transport.write(utf8.encode(prompt(1, 'session')));
        await transport.write(utf8.encode(prompt(2, 'session')));
        expect(channels.single.types, ['hello', 'input', 'input']);

        channels.single.send({
          'type': 'lease',
          'bridgeId': _bridgeId,
          'writer': {'label': 'iPhone', 'idleSeconds': 0},
          'acceptedInputs': 1,
        });
        await _waitUntil(() => channels.single.closed);

        expect(
          transport.promptDelivery('session', requestId: 1),
          AcpInputDelivery.delivered,
        );
        expect(
          transport.promptDelivery('session', requestId: 2),
          AcpInputDelivery.notSent,
        );
      },
    );

    test(
      'a prompt sent after an answered turn is not sent when the lease moved',
      () async {
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(_hello(canSend: true)),
        );
        await _waitUntil(() => transport.isConnected);
        await transport.write(utf8.encode(prompt(1, 'session')));
        // The first turn ends, and the lease moves before the follow-up the
        // app queued behind it reached the transport.
        channels.single
          ..send({
            'type': 'output',
            'bridgeId': _bridgeId,
            'sequence': 1,
            'data': {
              'jsonrpc': '2.0',
              'id': 1,
              'result': {'stopReason': 'end_turn'},
            },
          })
          ..send({
            'type': 'lease',
            'bridgeId': _bridgeId,
            'writer': {'label': 'iPhone', 'idleSeconds': 0},
            'acceptedInputs': 1,
          });
        await _waitUntil(() => channels.single.closed);

        // The follow-up must not inherit the answered turn's delivery.
        expect(transport.promptDelivery('session'), AcpInputDelivery.notSent);
      },
    );

    test(
      'a prompt queued while reconnecting is not sent when the lease moved',
      () async {
        var attaches = 0;
        final (:transport, :channels) = _open(
          reconnectBackoff: const [Duration(milliseconds: 50)],
          answer: (channel, _) => channel.send(
            ++attaches == 1
                ? _hello(canSend: true)
                : _hello(
                    canSend: false,
                    writer: {'label': 'iPhone', 'idleSeconds': 0},
                  ),
          ),
        );
        final states = <MonkeyMuxAcpTransportState>[];
        transport.states.listen(states.add);
        await _waitUntil(() => transport.isConnected);
        await channels.single.remoteClose();
        await _waitUntil(
          () => states.any(
            (state) => state.status == MonkeyMuxAcpTransportStatus.reconnecting,
          ),
        );
        // The phone wakes and the user sends before the reconnect answers.
        await transport.write(utf8.encode(prompt(1, 'session')));
        await _waitUntil(
          () => states.last.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        );

        expect(transport.promptDelivery('session'), AcpInputDelivery.notSent);
        expect(channels.last.types, ['hello']);
      },
    );

    test(
      'a prompt written to a channel that dropped is of unknown fate',
      () async {
        var attaches = 0;
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(
            ++attaches == 1
                ? _hello(canSend: true)
                : _hello(
                    canSend: false,
                    writer: {'label': 'iPhone', 'idleSeconds': 0},
                  ),
          ),
        );
        final states = <MonkeyMuxAcpTransportState>[];
        transport.states.listen(states.add);
        await _waitUntil(() => transport.isConnected);
        await transport.write(utf8.encode(prompt(1, 'session')));
        await channels.single.remoteClose();
        await _waitUntil(
          () =>
              states.isNotEmpty &&
              states.last.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        );

        expect(transport.promptDelivery('session'), AcpInputDelivery.unknown);
      },
    );

    test(
      'resuming after another device used the chat offers take back',
      () async {
        final (:transport, channels: _) = _open(
          lastAcknowledgedSequence: 5,
          answer: (channel, _) => channel.send(
            _hello(
              canSend: false,
              writer: {'label': 'iPhone', 'idleSeconds': 0},
            ),
          ),
        );
        final states = <MonkeyMuxAcpTransportState>[];
        transport.states.listen(states.add);

        await _waitUntil(
          () =>
              states.isNotEmpty &&
              states.last.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        );
        expect(states.last.writer!.leaseLost, isTrue);
      },
    );

    test(
      'a lease notice without a count leaves prompts of unknown fate',
      () async {
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(_hello(canSend: true)),
        );
        await _waitUntil(() => transport.isConnected);
        await transport.write(utf8.encode(prompt(1, 'session')));
        // A bridge built before the count existed.
        channels.single.send({
          'type': 'lease',
          'bridgeId': _bridgeId,
          'writer': {'label': 'iPhone', 'idleSeconds': 0},
        });
        await _waitUntil(() => channels.single.closed);

        expect(transport.promptDelivery('session'), AcpInputDelivery.unknown);
      },
    );

    test('a busy sibling session cannot evict a running prompt', () async {
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(_hello(canSend: true)),
      );
      await _waitUntil(() => transport.isConnected);
      await transport.write(utf8.encode(prompt(1, 'long-turn')));
      for (var id = 2; id < 50; id++) {
        await transport.write(utf8.encode(prompt(id, 'fork')));
      }
      channels.single.send({
        'type': 'lease',
        'bridgeId': _bridgeId,
        'writer': {'label': 'iPhone', 'idleSeconds': 0},
        'acceptedInputs': 49,
      });
      await _waitUntil(() => channels.single.closed);

      expect(transport.promptDelivery('long-turn'), AcpInputDelivery.delivered);
      expect(transport.promptDelivery('fork'), AcpInputDelivery.delivered);
    });

    test('a reattach settles prompts from the channel that dropped', () async {
      var attaches = 0;
      final (:transport, :channels) = _open(
        answer: (channel, _) => channel.send(
          ++attaches == 1 ? _hello(canSend: true) : _hello(canSend: true)
            ..['previousAcceptedInputs'] = 1,
        ),
      );
      await _waitUntil(() => transport.isConnected);
      await transport.write(utf8.encode(prompt(1, 'session')));
      // A network switch: the same process reclaims the lease on a new channel.
      await channels.single.remoteClose();
      await _waitUntil(() => channels.length == 2 && transport.isConnected);
      channels.last.send({
        'type': 'lease',
        'bridgeId': _bridgeId,
        'writer': {'label': 'iPhone', 'idleSeconds': 0},
        'acceptedInputs': 0,
      });
      await _waitUntil(() => channels.last.closed);

      expect(transport.promptDelivery('session'), AcpInputDelivery.delivered);
    });

    test(
      'a wake-up probe settles prompts from the channel that dropped',
      () async {
        var attaches = 0;
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(
            ++attaches == 1
                  ? _hello(canSend: true)
                  : _hello(
                      canSend: false,
                      writer: {'label': 'iPhone', 'idleSeconds': 0},
                    )
              ..['previousAcceptedInputs'] = 0,
          ),
        );
        final states = <MonkeyMuxAcpTransportState>[];
        transport.states.listen(states.add);
        await _waitUntil(() => transport.isConnected);
        await transport.write(utf8.encode(prompt(1, 'session')));
        await channels.single.remoteClose();
        await _waitUntil(
          () =>
              states.isNotEmpty &&
              states.last.status == MonkeyMuxAcpTransportStatus.heldElsewhere,
        );

        // The bridge took nothing from the dropped channel.
        expect(transport.promptDelivery('session'), AcpInputDelivery.notSent);
        // Another device has the chat now, so it does not go out again.
        expect(channels.last.types, isNot(contains('input')));
      },
    );

    test('a frame for another device sharing the chat keeps its place in '
        'the sequence and delivers nothing', () async {
      final (:transport, :channels) = _open(
        heartbeatInterval: const Duration(milliseconds: 10),
        answer: (channel, _) => channel.send(_hello(canSend: true)),
      );
      final delivered = <AcpDecodedFrame>[];
      transport.incomingFrames.listen(delivered.add);
      final errors = <MonkeyMuxAcpBridgeException>[];
      transport.errors.listen(errors.add);
      await _waitUntil(() => transport.isConnected);

      channels.single
        ..send({
          'type': 'output',
          'bridgeId': _bridgeId,
          'sequence': 1,
          'passive': true,
        })
        ..send({
          'type': 'output',
          'bridgeId': _bridgeId,
          'sequence': 2,
          'data': {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {'sessionId': 'session'},
          },
        });
      await _waitUntil(() => delivered.isNotEmpty);

      // The second frame followed the first without a gap.
      expect(delivered.single.message['method'], 'session/update');
      expect(errors, isEmpty);
      await _waitUntil(
        () => channels.single.frames.any(
          (frame) => frame['type'] == 'ack' && frame['ack'] == 2,
        ),
      );
    });

    test('tells a bridge that shares the chat which sessions are open, in '
        'each hello and when that changes', () async {
      List<Object?> declared(_Channel channel) => [
        for (final frame in channel.frames)
          if (frame['type'] == 'sessions') frame['sessions'],
      ];
      for (final shares in [true, false]) {
        final (:transport, :channels) = _open(
          answer: (channel, _) => channel.send(
            _hello(
              canSend: true,
            )..['capabilities'] = ['writer_lease', if (shares) 'shared_attach'],
          ),
        );
        // Named before the channel opens, so the hello says it.
        transport.setOpenSessions({'b', 'a'});
        await _waitUntil(() => transport.isConnected);
        expect(channels.single.frames.first['sessions'], ['a', 'b']);
        expect(declared(channels.single), isEmpty);

        // The same sessions again say nothing new. An older bridge is never
        // sent a frame it would refuse.
        transport
          ..setOpenSessions({'a', 'b'})
          ..setOpenSessions({'b'});
        expect(
          declared(channels.single),
          shares
              ? [
                  ['b'],
                ]
              : isEmpty,
        );

        await channels.single.remoteClose();
        await _waitUntil(() => channels.length == 2 && transport.isConnected);
        expect(channels.last.frames.first['sessions'], ['b']);
        expect(declared(channels.last), isEmpty);
        transport.setOpenSessions(const <String>{});
        expect(declared(channels.last), shares ? [isEmpty] : isEmpty);

        // A hello that names no session leaves the bridge's record as it
        // was, so the client says again that it has none open.
        await channels.last.remoteClose();
        await _waitUntil(() => channels.length == 3 && transport.isConnected);
        expect(channels.last.frames.first.containsKey('sessions'), isFalse);
        expect(declared(channels.last), shares ? [isEmpty] : isEmpty);
        await transport.close();
      }
    });

    test('writes a change to a queue of prompts only to a bridge that keeps '
        'one, and says whether it did', () async {
      const op = {'op': 'add', 'ref': 'r1', 'sessionId': 's', 'id': 'q1'};
      List<Object?> written(_Channel channel) => [
        for (final frame in channel.frames)
          if (frame['type'] == 'queue') frame['data'],
      ];
      for (final keepsQueue in [true, false]) {
        var answers = true;
        void hello(_Channel channel) => channel.send(
          _hello(canSend: true)
            ..['capabilities'] = [
              'writer_lease',
              'shared_attach',
              if (keepsQueue) 'shared_queue',
            ],
        );
        final (:transport, :channels) = _open(
          answer: (channel, _) {
            if (answers) hello(channel);
          },
        );
        // Not written before the bridge has said what it does.
        expect(transport.sharesQueue, isFalse);
        expect(transport.sendQueueOp(op), isFalse);
        await _waitUntil(() => transport.isConnected);
        expect(transport.sharesQueue, keepsQueue);
        // An older bridge is never sent a frame it would refuse.
        expect(transport.sendQueueOp(op), keepsQueue);
        expect(written(channels.single), keepsQueue ? [op] : isEmpty);

        // Nor is it written to a channel that dropped, or to the next
        // before the bridge has answered its hello: the caller sends it
        // again once connected.
        answers = false;
        await channels.single.remoteClose();
        expect(transport.sendQueueOp(op), isFalse);
        await _waitUntil(
          () =>
              channels.length == 2 &&
              channels.last.frames.any((frame) => frame['type'] == 'hello'),
        );
        expect(transport.sendQueueOp(op), isFalse);
        hello(channels.last);
        await _waitUntil(() => transport.isConnected);
        expect(written(channels.last), isEmpty);
        expect(transport.sendQueueOp(op), keepsQueue);
        await transport.close();
      }
    });

    group('input lost with a connection', () {
      Future<_CountingBridge> connected({bool givesCount = true}) async {
        final bridge = _CountingBridge(givesCount: givesCount);
        await _waitUntil(() => bridge.transport.isConnected);
        return bridge;
      }

      test('goes out again, in order and before what came after', () async {
        final bridge = await connected();
        final outcomes = [bridge.prompt(1, session: 'other')];
        await _settle();
        bridge.losing = true;
        bridge.connection.request('session/set_mode', id: 'mode').ignore();
        outcomes.add(bridge.prompt(2));
        await _settle();
        expect(bridge.got, [1]);
        await bridge.breakLink(
          () => outcomes.add(bridge.prompt(3, session: 'third')),
        );

        expect(bridge.got, [1, 'session/set_mode', 2, 3]);
        for (final id in [1, 2, 3]) {
          bridge.output({
            'id': id,
            'result': {'stopReason': 'end_turn', 'of': id},
          });
        }
        expect(
          [
            for (final outcome in await Future.wait(outcomes))
              (outcome! as Map)['of'],
          ],
          [1, 2, 3],
        );
      });

      test('survives a second break, also one before it went out', () async {
        final bridge = await connected();
        bridge.losing = true;
        unawaited(bridge.prompt(1));
        await _settle();
        // This connection breaks before the chat has all it missed.
        bridge.silent = true;
        await bridge.breakLink();
        expect(bridge.transport.isConnected, isTrue);
        expect(bridge.got, isEmpty);
        // This one takes the frame out, and loses it again.
        bridge
          ..silent = false
          ..replay = (_) => bridge.losing = true;
        await bridge.breakLink();
        expect(bridge.channels.last.types, contains('input'));
        expect(bridge.got, isEmpty);
        await bridge.breakLink();
        expect(bridge.got, [1]);
        await bridge.breakLink();
        expect(bridge.got, [1]);
      });

      test('a prompt the user stopped does not go out', () async {
        final bridge = await connected();
        bridge.losing = true;
        final outcome = bridge.prompt(1);
        await bridge.cancel();
        await _settle();
        await bridge.breakLink();
        expect(_fate(await outcome), _neverArrived);
        expect(bridge.got, isEmpty);

        // The same when the stop comes during the break.
        bridge.losing = true;
        final second = bridge.prompt(2);
        await _settle();
        await bridge.breakLink(bridge.cancel);
        expect(_fate(await second), _neverArrived);
        expect(bridge.got, isEmpty);
      });

      test('nor does input for a running turn, but the stop does', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        bridge.losing = true;
        final outcome = bridge.steer();
        await bridge.cancel();
        await _settle();
        await bridge.breakLink();
        expect(_fate(await outcome), _neverArrived);
        expect(bridge.got, [1, 'session/cancel']);
      });

      test('a stop still ends a turn whose prompt has its answer', () async {
        final bridge = await connected();
        final running = bridge.prompt(1);
        await _settle();
        // As an agent of ACP v2 does.
        bridge
          ..turns.add('chat')
          ..output({
            'id': 1,
            'result': {'messageId': 'm1'},
          });
        await running;
        bridge.losing = true;
        final outcome = bridge.prompt(2);
        await bridge.cancel();
        await _settle();
        await bridge.breakLink();
        expect(_fate(await outcome), _neverArrived);
        expect(bridge.got, [1, 'session/cancel']);
      });

      test(
        'rejecting an insertion does not lose Stop for the active turn',
        () async {
          for (final stillRunning in [true, false]) {
            final bridge = await connected();
            final first = bridge.prompt(1);
            await _settle();
            bridge.output({
              'id': 1,
              'result': {'messageId': 'm1'},
            });
            await first;
            final insertion = bridge.prompt(2);
            await _settle();
            bridge.losing = true;
            await bridge.cancel();
            await _settle();
            if (stillRunning) bridge.turns.add('chat');
            bridge.replay = (channel) => bridge.output({
              'id': 2,
              'error': {'code': -32602, 'message': 'Cannot insert'},
            }, to: channel);
            await bridge.breakLink();
            expect(await insertion, isA<AcpRemoteException>());
            expect(bridge.got, [1, 2, if (stillRunning) 'session/cancel']);
            await bridge.close();
          }
        },
      );

      test('a request that nobody waits for does not go out', () async {
        final bridge = await connected();
        bridge.losing = true;
        bridge.connection.request('session/set_mode', id: 'late').ignore();
        await _settle();
        // As when its time is up.
        bridge.connection.cancelRequest('late');
        final refused = bridge.connection
            .request(
              'session/prompt',
              id: 1,
              noTimeout: true,
              maySendAgain: () => false,
            )
            .then<Object?>((_) => null, onError: (Object error) => error);
        await _settle();
        await bridge.breakLink();
        expect(_fate(await refused), _neverArrived);
        expect(bridge.got, isEmpty);
      });

      test('input for a turn or a rewind typed during the break does not go '
          "into another device's turn", () async {
        final bridge = await connected();
        bridge
          ..losing = true
          ..replay = (channel) => bridge.output({
            'method': 'monkeyssh/peer/prompt',
            'params': {'sessionId': 'chat', 'requestId': 9},
          }, to: channel);
        unawaited(bridge.prompt(1, session: 'other'));
        await _settle();
        final outcomes = <Future<Object?>>[];
        await bridge.breakLink(() {
          outcomes
            ..add(bridge.steer())
            ..add(bridge.steer(method: 'session/rewind'))
            ..add(bridge.prompt(2));
        });
        expect(_fate(await outcomes[0]), _neverArrived);
        expect(_fate(await outcomes[1]), _neverArrived);
        // This one waits for its turn at the agent.
        expect(bridge.got, [1, 2]);
      });

      test('nor does one from during the break', () async {
        final bridge = await connected();
        bridge.losing = true;
        unawaited(bridge.prompt(1));
        await _settle();
        await bridge.breakLink(() async {
          for (final id in ['late', 'mode']) {
            bridge.connection
                // Asked only of what was lost.
                .request('session/set_mode', id: id, maySendAgain: () => false)
                .ignore();
          }
          await _settle();
          bridge.connection.cancelRequest('late');
        });
        expect(bridge.got, [1, 'session/set_mode']);
        expect(bridge.messages.last['id'], 'mode');
      });

      Map<String, Object?> state(String state, {String session = 'chat'}) => {
        'method': 'session/update',
        'params': {
          'sessionId': session,
          'update': {'sessionUpdate': 'state_update', 'state': state},
        },
      };

      test('a stop goes out again only while its turn runs', () async {
        for (final (ending, resent) in <(Map<String, Object?>?, bool)>[
          (null, true),
          // The turn ended.
          (
            {
              'id': 1,
              'result': {'stopReason': 'end_turn'},
            },
            false,
          ),
          // Another device's turn began.
          (
            {
              'method': 'monkeyssh/peer/prompt',
              'params': {'sessionId': 'chat', 'requestId': 9},
            },
            false,
          ),
          // The same in another chat of this agent.
          (
            {
              'method': 'monkeyssh/peer/prompt',
              'params': {'sessionId': 'other', 'requestId': 9},
            },
            true,
          ),
          // An agent of ACP v2 took the prompt, and its turn runs.
          (
            {
              'id': 1,
              'result': {'messageId': 'm1'},
            },
            true,
          ),
          // Such a turn goes on, ends, and ends in another chat.
          (state('running'), true),
          (state('idle'), false),
          (state('idle', session: 'other'), true),
        ]) {
          final bridge = await connected();
          unawaited(bridge.prompt(1));
          await _settle();
          bridge.losing = true;
          await bridge.cancel();
          await _settle();
          if (ending != null) {
            bridge.replay = (channel) => bridge.output(ending, to: channel);
          }
          await bridge.breakLink();
          expect(bridge.got, [
            1,
            if (resent) 'session/cancel',
          ], reason: '$ending');
          await bridge.close();
        }
      });

      test(
        'an untracked completion must not cancel Stop for another chat',
        () async {
          for (final stillRunning in [true, false]) {
            final bridge = await connected();
            final sent = bridge.prompt(1);
            await _settle();
            bridge.output({
              'id': 1,
              'result': {'messageId': 'm1'},
            });
            await sent;
            if (stillRunning) bridge.turns.add('chat');
            bridge.losing = true;
            await bridge.cancel();
            await _settle();
            bridge.replay = (channel) => bridge.output({
              'id': 99,
              'result': {'stopReason': 'end_turn'},
            }, to: channel);
            await bridge.breakLink();
            expect(bridge.got, [1, if (stillRunning) 'session/cancel']);
            await bridge.close();
          }
        },
      );

      test('a stop typed during the break spares the next turn', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        bridge.replay = (channel) => bridge
          ..output({
            'id': 1,
            'result': {'stopReason': 'end_turn'},
          }, to: channel)
          ..output({
            'method': 'monkeyssh/peer/prompt',
            'params': {'sessionId': 'chat', 'requestId': 9},
          }, to: channel);
        await bridge.breakLink(bridge.cancel);
        expect(bridge.got, [1]);
      });

      /// Loses a request, so that input waits after the next reconnect, and
      /// has [during] run while it does.
      Future<void> whileCatchingUp(
        _CountingBridge bridge,
        Future<void> Function() during,
      ) async {
        bridge.losing = true;
        bridge.connection.request('session/set_mode', id: 'mode').ignore();
        await _settle();
        bridge.silent = true;
        await bridge.breakLink();
        await during();
        await _settle();
        bridge.channels.last.send({'type': 'status', 'bridge': bridge._bridge});
        await _settle();
      }

      test('says while the chat catches up which prompts the agent had before '
          'the break', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        bridge.losing = true;
        unawaited(bridge.prompt(2));
        final had = <AcpInputDelivery>[];
        await whileCatchingUp(bridge, () async {
          unawaited(bridge.prompt(3));
          await _settle();
          for (final id in [1, 2, 3]) {
            had.add(bridge.transport.promptDelivery('chat', requestId: id));
          }
        });
        expect(had, [
          AcpInputDelivery.delivered,
          AcpInputDelivery.notSent,
          AcpInputDelivery.notSent,
        ]);
      });

      test('a prompt typed and stopped while the chat catches up does not go '
          'out', () async {
        for (final otherTurnEnded in [false, true]) {
          final bridge = await connected();
          late Future<Object?> outcome;
          await whileCatchingUp(bridge, () async {
            outcome = bridge.prompt(1);
            await bridge.cancel();
            await _settle();
            if (otherTurnEnded) bridge.output(state('idle'));
          });
          expect(bridge.got, ['session/set_mode']);
          expect(_fate(await outcome), _neverArrived);
          await bridge.close();
        }
      });

      test('nor does input for a running turn, but one typed after the stop '
          'does', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        late Future<Object?> steered;
        await whileCatchingUp(bridge, () async {
          steered = bridge.steer();
          await bridge.cancel();
          unawaited(bridge.prompt(2));
        });
        expect(bridge.got, [1, 'session/set_mode', 'session/cancel', 2]);
        expect(_fate(await steered), _neverArrived);
      });

      test('an answer goes out again only while its request is open', () async {
        for (final (ending, resent) in <(Map<String, Object?>?, bool)>[
          (null, true),
          // Another device answered.
          (
            {
              'method': 'monkeyssh/peer/request_resolved',
              'params': {'requestId': 'ask'},
            },
            false,
          ),
          // The agent took it back.
          (
            {
              'method': r'$/cancel_request',
              'params': {'requestId': 'ask'},
            },
            false,
          ),
          // The agent asks something else by the same id.
          (
            {
              'id': 'ask',
              'method': 'session/request_permission',
              'params': <String, Object?>{},
            },
            false,
          ),
        ]) {
          final bridge = await connected();
          final asked = bridge.connection.serverRequests.first;
          bridge.output({
            'id': 'ask',
            'method': 'session/request_permission',
            'params': <String, Object?>{},
          });
          final request = await asked;
          bridge.losing = true;
          await request.respond({'outcome': 'allow'});
          await _settle();
          if (ending != null) {
            bridge.replay = (channel) => bridge.output(ending, to: channel);
          }
          await bridge.breakLink();
          expect(bridge.got, [if (resent) 'answer ask'], reason: '$ending');
          await bridge.close();
        }
      });

      test('a question from before a break can be answered during it and '
          'after it', () async {
        for (final during in [true, false]) {
          final bridge = await connected();
          final asked = bridge.connection.serverRequests.first;
          bridge.output({
            'id': 'ask',
            'method': 'session/request_permission',
            'params': <String, Object?>{},
          });
          final request = await asked;
          Future<void> answer() => request.respond({'outcome': 'allow'});
          await bridge.breakLink(during ? answer : null);
          if (!during) await answer();
          await _settle();
          await bridge.breakLink();
          expect(bridge.got, ['answer ask'], reason: 'during: $during');
          await bridge.close();
        }
      });

      test("a prompt does not go out into another device's turn", () async {
        final bridge = await connected();
        bridge.losing = true;
        final outcome = bridge.prompt(1);
        await _settle();
        bridge.replay = (channel) => bridge.output({
          'method': 'monkeyssh/peer/prompt',
          'params': {'sessionId': 'chat', 'requestId': 9},
        }, to: channel);
        await bridge.breakLink();
        expect(_fate(await outcome), _neverArrived);
        expect(bridge.got, isEmpty);
      });

      test('an overflow invalidates a pending steer and rewind even without lost sends', () async {
        final bridge = await connected();
        bridge.gap = true;
        final outcomes = <Future<Object?>>[];
        await bridge.breakLink(() {
          outcomes
            ..add(bridge.steer())
            ..add(bridge.steer(method: 'session/rewind'))
            ..add(bridge.prompt(2));
        });
        expect(bridge.got, [2]);
        expect(_fate(await outcomes[0]), _neverArrived);
        expect(_fate(await outcomes[1]), _neverArrived);
      });

      test(
        'a prompt does not go out when part of the replay is gone',
        () async {
          final bridge = await connected();
          unawaited(bridge.prompt(1));
          await _settle();
          bridge.losing = true;
          final outcome = bridge.prompt(2, session: 'other');
          await bridge.cancel();
          await _settle();
          bridge.gap = true;
          await bridge.breakLink();
          expect(_fate(await outcome), _neverArrived);
          expect(bridge.got, [1, 'session/cancel']);
        },
      );

      test('nothing goes out again when the bridge gives no count', () async {
        final bridge = await connected(givesCount: false);
        final running = bridge.prompt(1, session: 'other');
        await _settle();
        bridge.turns.add('other');
        bridge.losing = true;
        final lost = bridge.prompt(2);
        Object? end;
        unawaited(lost.then((outcome) => end = outcome));
        await _settle();
        await bridge.breakLink();
        await _settle();
        // An older bridge names no session, so this may be the turn of either.
        expect(end, isNull);
        bridge.turns.clear();
        bridge.output({
          'id': 1,
          'result': {'stopReason': 'end_turn'},
        });
        expect(_fate(await lost), _maybeArrived);
        expect(await running, {'stopReason': 'end_turn'});
        expect(bridge.got, [1]);
      });

      test('one that nobody knows of ends once the turn before it does, '
          'which can be without an answer', () async {
        final bridge = await connected(givesCount: false);
        final running = bridge.prompt(1);
        await _settle();
        // As an agent of ACP v2 does.
        bridge
          ..turns.add('chat')
          ..output({
            'id': 1,
            'result': {'messageId': 'm1'},
          });
        await running;
        bridge.losing = true;
        final lost = bridge.prompt(2);
        await _settle();
        await bridge.breakLink();
        await _settle();
        bridge
          ..turns.clear()
          ..output(state('idle'));
        expect(
          _fate(await lost.timeout(const Duration(seconds: 5))),
          _maybeArrived,
        );
        expect(bridge.got, [1]);
      });

      test('an answer right behind the news that no turn runs still '
          'counts', () async {
        final bridge = await connected(givesCount: false);
        final outcome = bridge.prompt(1);
        await _settle();
        bridge.behindStatus = (channel) => bridge.output({
          'id': 1,
          'result': {'stopReason': 'end_turn'},
        }, to: channel);
        await bridge.breakLink();
        expect(await outcome, {'stopReason': 'end_turn'});
      });

      test('also when that was asked twice at once', () async {
        final bridge = await connected(givesCount: false);
        final outcome = bridge.prompt(1);
        await _settle();
        // As the chat does as soon as it is connected again.
        unawaited(
          bridge.transport.states
              .firstWhere(
                (state) =>
                    state.status == MonkeyMuxAcpTransportStatus.connected,
              )
              .then((_) => bridge.transport.readStatus()),
        );
        var answers = 0;
        void answer(_Channel channel) {
          answers += 1;
          if (answers == 1) {
            bridge.behindStatus = answer;
          } else {
            bridge.output({
              'id': 1,
              'result': {'stopReason': 'end_turn'},
            }, to: channel);
          }
        }

        bridge.behindStatus = answer;
        await bridge.breakLink();
        expect(await outcome, {'stopReason': 'end_turn'});
        expect(answers, 2);
      });

      test('it is handed back when the agent has exited', () async {
        final bridge = await connected();
        bridge.losing = true;
        final outcome = bridge.prompt(1);
        await _settle();
        bridge.state = 'exited';
        await bridge.breakLink();
        expect(_fate(await outcome), _neverArrived);
        expect(bridge.got, isEmpty);
      });

      test('a change to the queue waits behind it', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        bridge.losing = true;
        unawaited(bridge.prompt(2, session: 'other'));
        await bridge.cancel();
        await _settle();
        // As the chat does as soon as it is connected again.
        unawaited(
          bridge.transport.states
              .firstWhere(
                (state) =>
                    state.status == MonkeyMuxAcpTransportStatus.connected,
              )
              .then((_) => bridge.transport.sendQueueOp({'op': 'promote'})),
        );
        await bridge.breakLink();
        expect(bridge.got, [1, 2, 'promote', 'session/cancel']);
      });

      test('large input is confirmed at once, small input is not', () async {
        final bridge = await connected();
        unawaited(bridge.prompt(1));
        await _settle();
        Iterable<String?> asked() => bridge.channels.last.types.where(
          (type) => type == 'input' || type == 'status',
        );
        expect(asked(), ['input']);
        bridge.connection
            .request(
              'session/prompt',
              id: 2,
              noTimeout: true,
              params: {'sessionId': 'chat', 'prompt': 'x' * 70000},
            )
            .ignore();
        await _settle();
        expect(asked(), ['input', 'input', 'status']);
      });
    });

    test('an older bridge without the lease keeps the writer error', () async {
      final (:transport, channels: _) = _open(
        answer: (channel, _) =>
            channel.send(_hello(canSend: false, leaseAware: false)),
      );

      final error = await transport.errors.first;
      expect(error.kind, MonkeyMuxAcpBridgeErrorKind.nonWriter);
    });

    test(
      'a lease-aware writer sends heartbeats; an older bridge gets none',
      () async {
        for (final leaseAware in [true, false]) {
          final (:transport, :channels) = _open(
            heartbeatInterval: const Duration(milliseconds: 10),
            answer: (channel, _) =>
                channel.send(_hello(canSend: true, leaseAware: leaseAware)),
          );
          await _waitUntil(() => transport.isConnected);
          await Future<void>.delayed(const Duration(milliseconds: 60));
          final acks = channels.single.types.where((type) => type == 'ack');
          expect(
            acks.length,
            leaseAware ? greaterThan(1) : 0,
            reason: '$leaseAware',
          );
          await transport.close();
        }
      },
    );

    test('device labels name the platform and form factor only', () {
      expect(
        acpDeviceLabelFor(TargetPlatform.iOS, shortestSide: 390),
        'iPhone',
      );
      expect(acpDeviceLabelFor(TargetPlatform.iOS, shortestSide: 820), 'iPad');
      expect(
        acpDeviceLabelFor(TargetPlatform.android, shortestSide: 412),
        'Android phone',
      );
      expect(
        acpDeviceLabelFor(TargetPlatform.android, shortestSide: 800),
        'Android tablet',
      );
      expect(acpDeviceLabelFor(TargetPlatform.macOS, shortestSide: 900), 'Mac');
      expect(
        acpDeviceLabelFor(TargetPlatform.windows, shortestSide: 900),
        'Windows PC',
      );
    });
  });
}
