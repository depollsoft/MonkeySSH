import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

// ignore_for_file: public_member_api_docs

import 'package:archive/archive.dart' show getCrc32;
import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, AsyncError, ProviderContainer;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/terminal_chat_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_card_deltas.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_executable_probe.dart';
import 'package:monkeyssh/domain/services/acp_history_load_worker.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/host_script_shell.dart';
import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';
import '../../helpers/recording_diagnostics_logger.dart';
import '../../support/acp_timeline_description.dart';

const _bridgeId = '0123456789abcdef0123456789abcdef';
const _otherBridgeId = 'fedcba9876543210fedcba9876543210';
const _commandHash =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

class _DecodeDiagnostics extends NoopDiagnosticsLogger {
  void Function()? onStarted;
  final completed = Completer<void>();
  bool offloaded = false;

  @override
  void debug(
    String category,
    String message, {
    Map<String, Object?> fields = const {},
  }) {
    if (message == 'large_frame_decode_started') onStarted?.call();
    if (message == 'large_frame_decoded') {
      offloaded = fields['offloaded'] == true;
      if (!completed.isCompleted) completed.complete();
    }
  }
}

MonkeyMuxAcpBridgeService _bridgeService({DiagnosticsLogger? diagnostics}) =>
    MonkeyMuxAcpBridgeService(
      installer: _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/helper',
          platform: 'linux-amd64',
          version: 'test',
        ),
      ),
      diagnostics: diagnostics,
    );

Future<({MonkeyMuxAcpTransport transport, _TestChannel channel})>
_openHistoryTransport(
  _DecodeDiagnostics diagnostics, {
  int maxFrameBytes = monkeyMuxAcpBridgeMaxFrameBytes,
}) async {
  late _TestChannel channel;
  channel = _TestChannel(
    onWrite: (value) {
      if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
      channel.addText(
        _frame({
          'version': 1,
          'type': 'hello',
          'bridgeId': _bridgeId,
          'clientId': _otherBridgeId,
          'canSend': true,
          'bridge': _metadata(),
        }),
      );
    },
  );
  final client = MockSshClient();
  when(() => client.execute(any(), pty: any(named: 'pty')))
      .thenAnswer((_) async => channel.session);
  final transport = _bridgeService(diagnostics: diagnostics).connect(
    sessionProvider: () async => _sshSession(client),
    bridgeId: _bridgeId,
    providerId: 'pi',
    reconnectBackoff: const [],
    maxFrameBytes: maxFrameBytes,
  );
  addTearDown(transport.close);
  await _waitUntil(() => transport.isConnected);
  return (transport: transport, channel: channel);
}

String _historyOutput(int sequence, Map<String, Object?> data) => _frame({
  'version': 1,
  'type': 'output',
  'bridgeId': _bridgeId,
  'sequence': sequence,
  'data': data,
});

/// Sends tool cards on one channel as the bridge does: the first of a slot
/// whole, and the next ones as what changed.
class _CardSender {
  final _slots = <int, ({int sequence, Uint8List frame})>{};

  String send(int sequence, Map<String, Object?> data, {int slot = 0}) {
    final text = _historyOutput(sequence, data).trim();
    final frame = utf8.encode(text);
    final base = _slots[slot];
    _slots[slot] = (sequence: sequence, frame: frame);
    if (base == null) {
      return '{"card":{"slot":$slot,"sequence":$sequence},'
          '${text.substring(1)}\n';
    }
    // The frames differ in their sequence, and from some point in the data on.
    final baseData = utf8.decode(base.frame).indexOf('"data"');
    final data0 = text.indexOf('"data"');
    var same = 0;
    while (baseData + same < base.frame.length &&
        base.frame[baseData + same] == frame[data0 + same]) {
      same += 1;
    }
    return _frame({
      'card': {
        'slot': slot,
        'sequence': sequence,
        'base': base.sequence,
        'sum': getCrc32(frame).toRadixString(16).padLeft(8, '0'),
        'parts': [
          text.substring(0, data0),
          baseData,
          same,
          utf8.decode(frame.sublist(data0 + same)),
        ],
      },
      'version': 1,
      'type': 'output',
      'bridgeId': _bridgeId,
      'sequence': sequence,
      'data': const {
        'method': 'session/update',
        'params': {
          'sessionId': 'session-1',
          'update': {'sessionUpdate': 'tool_call_update'},
        },
      },
    });
  }

  /// A frame that has the key of a mark near its start, but no mark.
  static String lookalike(int sequence, Map<String, Object?> data) =>
      '{"card":"gold",${_historyOutput(sequence, data).substring(1)}';

  /// Makes the next change of [slot] build on a card the app does not have.
  void lose(int slot) {
    final base = _slots[slot]!;
    _slots[slot] = (sequence: base.sequence + 100, frame: base.frame);
  }
}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

final class _FakeInstaller extends MonkeyMuxInstallerService {
  _FakeInstaller(this.installation, {this.onEnsureInstalled})
    : super(
        manifestFuture: Future.value(
          const MonkeyMuxManifest(version: 'test', entries: []),
        ),
        remoteFileService: const RemoteFileService(),
      );

  final MonkeyMuxInstallation installation;
  final Future<void> Function(SshSession session)? onEnsureInstalled;
  int ensureCount = 0;
  MonkeyMuxInstallConfirmation? lastConfirmInstall;
  SshExecPriority? lastPriority;

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async {
    ensureCount += 1;
    lastConfirmInstall = confirmInstall;
    lastPriority = priority;
    await onEnsureInstalled?.call(session);
    return installation;
  }
}

final class _TestChannel {
  _TestChannel({this.onWrite}) {
    when(() => session.done).thenAnswer((_) => _done.future);
    when(() => session.stdout).thenAnswer((_) => stdout.stream);
    when(() => session.stderr).thenAnswer((_) => stderr.stream);
    when(() => session.write(any())).thenAnswer((invocation) {
      final bytes = invocation.positionalArguments.single as Uint8List;
      writes.add(List<int>.of(bytes));
      onWrite?.call(utf8.decode(bytes));
    });
    when(session.close).thenAnswer((_) {
      localCloseCount += 1;
      if (!_done.isCompleted) _done.complete();
    });
  }

  final _done = Completer<void>();
  final session = MockSessionWithChannel();
  final stdout = StreamController<Uint8List>();
  final stderr = StreamController<Uint8List>();
  final List<List<int>> writes = [];
  final void Function(String value)? onWrite;
  int localCloseCount = 0;

  void addText(String value) {
    stdout.add(Uint8List.fromList(utf8.encode(value)));
  }

  void addSplitText(String value, List<int> splitOffsets) {
    final bytes = utf8.encode(value);
    var start = 0;
    for (final end in [...splitOffsets, bytes.length]) {
      stdout.add(Uint8List.fromList(bytes.sublist(start, end)));
      start = end;
    }
  }

  /// Ends the remote streams without awaiting delivery: the done events are
  /// flushed by the next pump, while awaiting `close()` on a controller whose
  /// subscription was cancelled from stdout's onDone can strand a widget
  /// test's next pump outside the fake-async microtask flush.
  Future<void> remoteClose() {
    if (!_done.isCompleted) _done.complete();
    unawaited(stdout.close());
    unawaited(stderr.close());
    return Future<void>.value();
  }
}

SshSession _sshSession(
  SSHClient client, {
  int connectionId = 1,
  bool windows = false,
}) {
  if (windows) {
    when(() => client.remoteVersion)
        .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
  } else {
    when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.9');
  }
  return SshSession(
    connectionId: connectionId,
    hostId: 7,
    client: client,
    config: const SshConnectionConfig(
      hostname: 'example.com',
      port: 22,
      username: 'demo',
    ),
  );
}

Map<String, Object?> _metadata({
  String id = _bridgeId,
  String state = 'running',
  int nextSequence = 0,
  int pendingRequestCount = 1,
}) => {
  'id': id,
  'providerId': 'builtin:copilot-cli',
  'sessionId': 'session-1',
  'cwd': '/home/demo/project with spaces',
  'provider': 'Copilot CLI',
  'commandHash': _commandHash,
  'state': state,
  'clientCount': 1,
  'pendingRequestCount': pendingRequestCount,
  'inFlightTurnCount': 0,
  'lastActivityUnix': 1700000000,
  'startedAtUnix': 1699999990,
  'nextSequence': nextSequence,
};

String _frame(Map<String, Object?> message) => '${jsonEncode(message)}\n';

Map<String, Object?> _decodeFrame(List<int> bytes) =>
    (jsonDecode(utf8.decode(bytes).trim()) as Map).map(
      (key, value) => MapEntry(key.toString(), value),
    );

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition was not met');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A bridge whose every connection [play]s its part after the hello, on
/// [_TestChannel]s that a test can cut off.
final class _HistoryBridge {
  _HistoryBridge({
    required this.nextSequence,
    required this.play,
    int lastAcknowledgedSequence = 0,
    bool listen = true,
    bool answersStatus = false,
  }) {
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          late _TestChannel channel;
          channel = _TestChannel(
            onWrite: (value) {
              final message = _decodeFrame(utf8.encode(value));
              if (message['type'] == 'status' && answersStatus) {
                addStatus(channel);
              }
              if (message['type'] != 'hello') return;
              final fresh = message['lastAck'] == 0;
              channel.addText(
                _frame({
                  'version': 1,
                  'type': 'hello',
                  'bridgeId': _bridgeId,
                  'clientId': _otherBridgeId,
                  'canSend': true,
                  if (fresh) 'replayMode': 'pending',
                  'bridge': _metadata(
                    nextSequence: nextSequence,
                    pendingRequestCount: 0,
                  ),
                }),
              );
              play(this, channel, message['lastAck']! as int);
            },
          );
          channels.add(channel);
          openedAt.add(clock.now());
          return channel.session;
        });
    transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'pi',
      lastAcknowledgedSequence: lastAcknowledgedSequence,
    );
    transport.states.listen((state) => statuses.add(state.status));
    if (listen) {
      transport.incomingFrames.listen((frame) => delivered.add(frame.message));
    }
  }

  final int nextSequence;
  final void Function(_HistoryBridge bridge, _TestChannel channel, int lastAck)
  play;
  late final MonkeyMuxAcpTransport transport;
  final channels = <_TestChannel>[];
  final openedAt = <DateTime>[];
  final statuses = <MonkeyMuxAcpTransportStatus>[];
  final delivered = <Map<String, Object?>>[];

  /// The pauses between the connections, in milliseconds.
  List<int> get pauses => [
    for (var i = 1; i < openedAt.length; i++)
      openedAt[i].difference(openedAt[i - 1]).inMilliseconds,
  ];

  void addHistory(_TestChannel channel) => channel.addText(
    _frame({
      'version': 1,
      'type': 'pending',
      'bridgeId': _bridgeId,
      'data': {'jsonrpc': '2.0', 'method': 'history'},
    }),
  );

  void endHistory(_TestChannel channel) => channel.addText(
    _frame({
      'version': 1,
      'type': 'replay_end',
      'bridgeId': _bridgeId,
      'replayMode': 'pending',
    }),
  );

  void addStatus(_TestChannel channel) => channel.addText(
    _frame({
      'version': 1,
      'type': 'status',
      'bridgeId': _bridgeId,
      'bridge': _metadata(nextSequence: nextSequence, pendingRequestCount: 0),
    }),
  );

  void close(FakeAsync async) {
    unawaited(transport.close());
    async.flushTimers();
  }
}

void main() {
  tearDown(resetQueuedSshExecsForTesting);

  group('history over a slow link', () {
    test('a bridge that cuts the history off is asked less and less often, but '
        'always again', () {
      fakeAsync((async) {
        final bridge = _HistoryBridge(
          nextSequence: 5,
          play: (bridge, channel, _) {
            bridge.addHistory(channel);
            unawaited(channel.remoteClose());
          },
        );
        async.elapse(const Duration(minutes: 1));

        expect(bridge.pauses.take(8), [
          200,
          500,
          1000,
          2000,
          4000,
          4000,
          4000,
          4000,
        ]);
        expect(bridge.pauses.length, inInclusiveRange(15, 20));
        expect(
          bridge.statuses,
          isNot(contains(MonkeyMuxAcpTransportStatus.failed)),
        );
        bridge.close(async);
      });
    });

    test('a catch-up that gets further with every connection goes on without '
        'longer pauses', () {
      fakeAsync((async) {
        final bridge = _HistoryBridge(
          nextSequence: 30,
          lastAcknowledgedSequence: 1,
          play: (bridge, channel, lastAck) {
            channel.addText(
              _historyOutput(lastAck + 1, {
                'jsonrpc': '2.0',
                'method': 'event/${lastAck + 1}',
              }),
            );
            if (lastAck < 29) unawaited(channel.remoteClose());
          },
        );
        async.elapse(const Duration(seconds: 10));

        expect(bridge.delivered, hasLength(29));
        expect(bridge.pauses, everyElement(200));
        bridge.close(async);
      });
    });

    test(
      'a connection that lasted counts as good, one that did not does not',
      () {
        for (final (lifetime, pauses) in [
          (const Duration(seconds: 10), [200, 200, 200, 200]),
          (const Duration(seconds: 9), [200, 500, 1000, 2000]),
        ]) {
          fakeAsync((async) {
            final bridge = _HistoryBridge(
              nextSequence: 1,
              lastAcknowledgedSequence: 1,
              play: (bridge, channel, _) =>
                  Timer(lifetime, () => unawaited(channel.remoteClose())),
            );
            async.elapse(const Duration(minutes: 1));
            expect([
              for (final pause in bridge.pauses.take(4))
                pause - lifetime.inMilliseconds,
            ], pauses);
            bridge.close(async);
          });
        }
      },
    );

    /// Sends a request at once and returns when, and how, it ended.
    (Duration?, Object?) requestOutcome(
      FakeAsync async,
      _HistoryBridge bridge,
      Duration limit,
    ) {
      final connection = AcpJsonRpcConnection(
        transport: bridge.transport,
        defaultRequestTimeout: const Duration(seconds: 60),
      );
      Duration? endedAfter;
      Object? failure;
      unawaited(
        connection
            .request('initialize')
            .then<void>((_) {}, onError: (Object error) => failure = error)
            .whenComplete(() => endedAfter = async.elapsed),
      );
      async.elapse(limit);
      return (endedAfter, failure);
    }

    test('a request waits for history that keeps arriving, and no longer than '
        '30 s once that stands still', () {
      fakeAsync((async) {
        final bridge = _HistoryBridge(
          nextSequence: 5,
          listen: false,
          play: (bridge, channel, _) {
            for (var second = 20; second <= 100; second += 20) {
              Timer(
                Duration(seconds: second),
                () => bridge.addHistory(channel),
              );
            }
          },
        );
        final (endedAfter, failure) = requestOutcome(
          async,
          bridge,
          const Duration(minutes: 5),
        );
        expect(failure, isA<AcpRequestTimeoutException>());
        expect(endedAfter!.inSeconds, 130);
        bridge.close(async);
      });
    });

    test('history that only ever starts over does not hold a request', () {
      fakeAsync((async) {
        final bridge = _HistoryBridge(
          nextSequence: 5,
          listen: false,
          play: (bridge, channel, _) {
            bridge.addHistory(channel);
            Timer(const Duration(seconds: 12), () {
              bridge.addHistory(channel);
              unawaited(channel.remoteClose());
            });
          },
        );
        final (endedAfter, failure) = requestOutcome(
          async,
          bridge,
          const Duration(minutes: 5),
        );
        expect(bridge.openedAt.length, greaterThan(4));
        expect(failure, isA<AcpRequestTimeoutException>());
        expect(endedAfter!.inSeconds, 60);
        bridge.close(async);
      });
    });

    test('an agent that never answers times out as ever once the history is '
        'complete, or 30 s after that', () {
      for (final (complete, ended) in [(20, 60), (50, 80)]) {
        fakeAsync((async) {
          final bridge = _HistoryBridge(
            nextSequence: 5,
            listen: false,
            play: (bridge, channel, _) {
              bridge.addHistory(channel);
              Timer(Duration(seconds: complete), () {
                bridge.endHistory(channel);
                // What the agent says next is not history.
                for (var sequence = 6; sequence < 100; sequence++) {
                  Timer(Duration(seconds: sequence), () {
                    channel.addText(
                      _historyOutput(sequence, {
                        'jsonrpc': '2.0',
                        'method': 'event/$sequence',
                      }),
                    );
                  });
                }
              });
            },
          );
          final (endedAfter, failure) = requestOutcome(
            async,
            bridge,
            const Duration(minutes: 2),
          );
          expect(failure, isA<AcpRequestTimeoutException>());
          expect(endedAfter!.inSeconds, ended);
          bridge.close(async);
        });
      }
    });

    test('answered status requests do not hold a request when the replay ends '
        'short of the handshake', () {
      fakeAsync((async) {
        final bridge = _HistoryBridge(
          nextSequence: 5,
          lastAcknowledgedSequence: 1,
          listen: false,
          answersStatus: true,
          play: (bridge, channel, _) => channel
            ..addText(
              _frame({
                'version': 1,
                'type': 'overflow',
                'bridgeId': _bridgeId,
                'retainedFrom': 4,
              }),
            )
            ..addText(
              _historyOutput(4, {'jsonrpc': '2.0', 'method': 'event/4'}),
            ),
        );
        var answers = 0;
        final polls = Timer.periodic(const Duration(seconds: 10), (_) {
          unawaited(bridge.transport.readStatus().then((_) => answers++));
        });
        final (endedAfter, failure) = requestOutcome(
          async,
          bridge,
          const Duration(minutes: 5),
        );
        polls.cancel();
        expect(answers, greaterThan(20));
        expect(failure, isA<AcpRequestTimeoutException>());
        expect(endedAfter!.inSeconds, 60);
        bridge.close(async);
      });
    });

    test('a status that waits behind history arrives, and fails 30 s after the '
        'history stood still', () {
      for (final silent in [false, true]) {
        fakeAsync((async) {
          final bridge = _HistoryBridge(
            nextSequence: 5,
            play: (bridge, channel, _) {
              for (final second in [25, 50, 75]) {
                Timer(
                  Duration(seconds: second),
                  () => bridge.addHistory(channel),
                );
              }
              if (silent) return;
              Timer(const Duration(seconds: 80), () {
                bridge
                  ..endHistory(channel)
                  ..addStatus(channel);
              });
            },
          );
          Duration? endedAfter;
          Object? failure;
          unawaited(
            bridge.transport
                .readStatus()
                .then<void>((_) {}, onError: (Object error) => failure = error)
                .whenComplete(() => endedAfter = async.elapsed),
          );
          async.elapse(const Duration(minutes: 3));
          expect(endedAfter!.inSeconds, silent ? 105 : 80);
          expect(failure, silent ? isA<TimeoutException>() : isNull);
          bridge.close(async);
        });
      }
    });
  });

  testWidgets('standalone start allows time for a session claim and launch', (
    tester,
  ) async {
    final client = MockSshClient();
    final channel = _TestChannel();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final start = _bridgeService().start(
      session: _sshSession(client),
      providerId: 'builtin:codex-acp',
      providerLabel: 'Codex',
      launchArgv: const ['codex-acp'],
      cwd: '/repo',
      resumeSessionId: 'session-1',
    );
    String? bridgeId;
    unawaited(
      start.then((result) {
        bridgeId = result.bridgeId;
      }),
    );
    await tester.pump();
    expect(channel.stdout.hasListener, isTrue);
    await tester.pump(const Duration(seconds: 18));
    expect(channel.localCloseCount, 0);
    channel.addText(
      _frame({'version': 1, 'type': 'started', 'bridgeId': _bridgeId}),
    );
    await channel.remoteClose();
    await tester.pump();
    // Stream cancellation can complete outside the fake microtask queue.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(bridgeId, _bridgeId);
  });

  testWidgets('stalled helper open fails and releases its queue slot', (
    tester,
  ) async {
    final opening = Completer<SSHSession>();
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) => opening.future);
    final session = _sshSession(client);
    var completed = false;
    final failed =
        expectLater(
          _bridgeService().list(session),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>()
                .having(
                  (error) => error.kind,
                  'kind',
                  MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
                )
                .having(
                  (error) => error.message,
                  'message',
                  contains('TimeoutException'),
                ),
          ),
        ).then((_) {
          completed = true;
        });
    await tester.pump();
    expect(activeQueuedSshExecCountForTesting(session.connectionId), 1);
    await tester.pump(const Duration(milliseconds: 14999));
    expect(completed, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(completed, isTrue);
    await failed;
    expect(activeQueuedSshExecCountForTesting(session.connectionId), 0);
    expect(pendingQueuedSshExecCountForTesting(session.connectionId), 0);
    final late = MockSessionWithChannel();
    opening.complete(late);
    await tester.pump();
    verify(late.channel.destroy).called(1);
  });

  testWidgets('stalled reconnect open times out and retries after backoff', (
    tester,
  ) async {
    final opening = Completer<SSHSession>();
    final client = MockSshClient();
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        if ((jsonDecode(value) as Map)['type'] != 'hello') return;
        channel.addText(
          _frame({
            'version': 1,
            'type': 'hello',
            'bridgeId': _bridgeId,
            'clientId': _otherBridgeId,
            'canSend': true,
            'bridge': _metadata(),
          }),
        );
      },
    );
    var calls = 0;
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
      calls++;
      return calls == 2 ? opening.future : Future.value(channel.session);
    });
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      reconnectBackoff: const [
        Duration(milliseconds: 100),
        Duration(milliseconds: 200),
      ],
      handshakeTimeout: const Duration(seconds: 1),
    );
    await tester.pump();
    expect(transport.isConnected, isTrue);
    await channel.remoteClose();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(calls, 2);
    expect(transport.isConnected, isFalse);
    await tester.pump(const Duration(milliseconds: 999));
    expect(calls, 2);
    await tester.pump(const Duration(milliseconds: 1));
    channel = _TestChannel(
      onWrite: (value) {
        if ((jsonDecode(value) as Map)['type'] != 'hello') return;
        channel.addText(
          _frame({
            'version': 1,
            'type': 'hello',
            'bridgeId': _bridgeId,
            'clientId': _otherBridgeId,
            'canSend': true,
            'bridge': _metadata(),
          }),
        );
      },
    );
    await tester.pump(const Duration(milliseconds: 199));
    expect(calls, 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, 3);
    expect(transport.isConnected, isTrue);
    final late = MockSessionWithChannel();
    opening.complete(late);
    await tester.pump();
    verify(late.channel.destroy).called(1);
    expect(transport.isConnected, isTrue);
    // Stream cancellation can complete outside the fake microtask flush. Keep
    // cleanup in the real async zone so its follow-up futures can also settle.
    await tester.runAsync(() async {
      await transport.close();
      await channel.remoteClose();
    });
  });

  testWidgets(
    'initial hello write error cleans up channel and handshake timer before '
    'reconnecting',
    (tester) async {
      final client = MockSshClient();
      var attempts = 0;
      late _TestChannel secondChannel;
      final firstChannel = _TestChannel(
        onWrite: (_) => throw StateError('broken pipe on hello'),
      );
      secondChannel = _TestChannel(
        onWrite: (value) {
          if ((jsonDecode(value) as Map)['type'] != 'hello') return;
          secondChannel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(),
            }),
          );
        },
      );
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
        attempts += 1;
        return Future.value(
          attempts == 1 ? firstChannel.session : secondChannel.session,
        );
      });

      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(milliseconds: 50)],
        handshakeTimeout: const Duration(milliseconds: 200),
      );

      await tester.pump();
      expect(attempts, 1);
      expect(firstChannel.localCloseCount, 1);
      expect(transport.isConnected, isFalse);

      // Reconnect succeeds on attempt 2, and the cancelled handshake timer
      // from attempt 1 must not tear down the live channel later.
      await tester.pump(const Duration(milliseconds: 50));
      expect(attempts, 2);
      expect(transport.isConnected, isTrue);

      await tester.pump(const Duration(milliseconds: 300));
      expect(transport.isConnected, isTrue);
      expect(attempts, 2);

      await tester.runAsync(() async {
        await transport.close();
        await firstChannel.remoteClose();
        await secondChannel.remoteClose();
      });
    },
  );

  testWidgets(
    'reconnectNow with resetAttempts cancels backoff and replaces a stalled '
    'handshake attempt',
    (tester) async {
      final client = MockSshClient();
      var calls = 0;
      _TestChannel makeLiveChannel() {
        late _TestChannel ch;
        return ch = _TestChannel(
          onWrite: (value) {
            if ((jsonDecode(value) as Map)['type'] != 'hello') return;
            ch.addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'bridge': _metadata(),
              }),
            );
          },
        );
      }

      final firstChannel = makeLiveChannel();
      final stalledHandshakeChannel = _TestChannel();
      final recoveredChannel = makeLiveChannel();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
        calls += 1;
        if (calls == 1) return Future.value(firstChannel.session);
        if (calls == 2) return Future.value(stalledHandshakeChannel.session);
        return Future.value(recoveredChannel.session);
      });

      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(seconds: 30)],
        handshakeTimeout: const Duration(seconds: 30),
      );
      await tester.pump();
      expect(transport.isConnected, isTrue);

      // Drop connection so the transport enters the 30s backoff timer.
      await firstChannel.remoteClose();
      await tester.pump();
      expect(transport.isConnected, isFalse);
      expect(calls, 1);

      // Non-reset nudge wakes the sleeping backoff timer immediately.
      expect(transport.reconnectNow(), isTrue);
      await tester.pump();
      expect(calls, 2);
      expect(transport.isConnected, isFalse);

      // While attempt 2 is stalled waiting on its hello reply, a non-reset
      // nudge leaves it alone, while resetAttempts: true closes it and opens a
      // fresh channel immediately.
      expect(transport.reconnectNow(), isFalse);
      expect(transport.reconnectNow(resetAttempts: true), isTrue);
      await tester.pump();
      expect(stalledHandshakeChannel.localCloseCount, 1);
      expect(calls, 3);
      expect(transport.isConnected, isTrue);

      await tester.runAsync(() async {
        await transport.close();
        await stalledHandshakeChannel.remoteClose();
        await recoveredChannel.remoteClose();
      });
    },
  );

  testWidgets(
    'abandoned SSH handshake channel is destroyed after EOF grace when peer '
    'ignores EOF',
    (tester) async {
      final client = MockSshClient();
      var calls = 0;
      final stalledSession = MockSessionWithChannel();
      final stalledDone = Completer<void>();
      final stalledStdout = StreamController<Uint8List>();
      final stalledStderr = StreamController<Uint8List>();
      when(() => stalledSession.done).thenAnswer((_) => stalledDone.future);
      when(() => stalledSession.stdout).thenAnswer((_) => stalledStdout.stream);
      when(() => stalledSession.stderr).thenAnswer((_) => stalledStderr.stream);
      when(() => stalledSession.write(any())).thenReturn(null);
      when(stalledSession.close).thenReturn(null);
      when(stalledSession.channel.destroy).thenAnswer((_) {
        if (!stalledDone.isCompleted) stalledDone.complete();
      });

      late _TestChannel recoveredChannel;
      recoveredChannel = _TestChannel(
        onWrite: (value) {
          if ((jsonDecode(value) as Map)['type'] != 'hello') return;
          recoveredChannel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(),
            }),
          );
        },
      );

      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
        calls += 1;
        return Future.value(
          calls == 1 ? stalledSession : recoveredChannel.session,
        );
      });

      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(seconds: 30)],
        handshakeTimeout: const Duration(seconds: 30),
      );
      await tester.pump();
      expect(calls, 1);

      expect(transport.reconnectNow(resetAttempts: true), isTrue);
      await tester.pump();
      expect(calls, 2);
      expect(transport.isConnected, isTrue);

      // Peer ignored EOF; after the 2s grace, closeAbandonedSshExec destroys
      // the underlying channel so the SSH queue slot is released.
      verifyNever(stalledSession.channel.destroy);
      await tester.pump(abandonedSshExecCloseGrace);
      verify(stalledSession.channel.destroy).called(1);

      await tester.runAsync(() async {
        await transport.close();
        await stalledStdout.close();
        await stalledStderr.close();
        await recoveredChannel.remoteClose();
      });
    },
  );

  testWidgets(
    'reconnectNow with resetAttempts coalesces an in-flight open and skips '
    'backoff if it fails',
    (tester) async {
      final inFlightOpen = Completer<SSHSession>();
      final client = MockSshClient();
      var calls = 0;
      late _TestChannel recoveredChannel;
      recoveredChannel = _TestChannel(
        onWrite: (value) {
          if ((jsonDecode(value) as Map)['type'] != 'hello') return;
          recoveredChannel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(),
            }),
          );
        },
      );
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((_) {
        calls += 1;
        return calls == 1
            ? inFlightOpen.future
            : Future.value(recoveredChannel.session);
      });

      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(seconds: 30)],
        handshakeTimeout: const Duration(seconds: 30),
      );
      await tester.pump();
      expect(calls, 1);

      // Explicit retry during an in-flight open coalesces without issuing a
      // duplicate execute() call.
      expect(transport.reconnectNow(resetAttempts: true), isTrue);
      await tester.pump();
      expect(calls, 1);

      // When the in-flight open fails, the coalesced retry fires immediately
      // instead of waiting out the 30s backoff.
      inFlightOpen.completeError(StateError('transient failure'));
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(calls, 2);
      expect(transport.isConnected, isTrue);

      await tester.runAsync(() async {
        await transport.close();
        await recoveredChannel.remoteClose();
      });
    },
  );

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(SshExecPriority.normal);
  });

  group('terminal sign-in command', () {
    AcpTerminalAuthLaunch launchFor({
      required List<String> launchArgv,
      List<String> args = const ['--login'],
      Map<String, String> env = const {'ACP_LOGIN': "it's 1"},
      String cwd = '/repo dir',
    }) => AcpTerminalAuthLaunch.forMethod(
      hostId: 1,
      providerId: AcpBuiltinProviderIds.copilotCli,
      providerLabel: 'Copilot CLI',
      method: AcpAuthMethod(
        id: 'terminal-login',
        name: 'Terminal login',
        type: AcpAuthMethod.terminalType,
        args: args,
        env: env,
      ),
      launchArgv: launchArgv,
      workingDirectory: cwd,
    );

    test('reruns the configured agent with method args and env on POSIX', () {
      final command = buildAcpTerminalAuthCommand(
        launchFor(launchArgv: const ['/opt/bin/copilot', '--acp']),
        isWindows: false,
      );
      // Same profile prefix as the bridge launch, then cwd, env, exact argv.
      expect(command, startsWith('/bin/sh -c '));
      final argv = decodeMonkeyMuxLoginShellSafeCommand(command);
      expect(argv.take(2), ['/bin/sh', '-c']);
      expect(argv[3], 'monkeyssh-sign-in');
      final script = argv[4];
      expect(script, contains('. ~/.zprofile'));
      expect(script, contains("cd -- '/repo dir'"));
      expect(script, contains(r"export ACP_LOGIN='it'\''s 1'"));
      expect(script, contains("exec '/opt/bin/copilot' '--acp' '--login'"));
    });

    test('applies env as PowerShell literals on Windows', () {
      final command = buildAcpTerminalAuthCommand(
        launchFor(launchArgv: const [r'C:\bin\copilot.exe', '--acp']),
        isWindows: true,
      );
      final script = decodeEncodedPowerShell(command);
      expect(script, contains("Set-Location -LiteralPath '/repo dir'"));
      expect(script, contains(r"$env:ACP_LOGIN='it''s 1';"));
      expect(script, contains(r"$__flAcpArgs=@('--acp','--login')"));
    });

    test('rejects environment names that are not plain identifiers', () {
      expect(
        () => buildAcpTerminalAuthCommand(
          launchFor(
            launchArgv: const ['copilot'],
            env: const {'BAD;rm -rf ~': '1'},
          ),
          isWindows: false,
        ),
        throwsA(isA<MonkeyMuxAcpBridgeException>()),
      );
    });

    test(
      'runs under a POSIX shell with literal args, env, cwd, and exit status',
      () async {
        final home = await Directory.systemTemp.createTemp('acp-sign-in-home');
        final cwd = await Directory('${home.path}/work dir')
            .create(recursive: true);
        addTearDown(() => home.delete(recursive: true));
        final command = buildAcpTerminalAuthCommand(
          launchFor(
            launchArgv: const [
              '/bin/sh',
              '-c',
              r'printf "%s|%s|%s" "$ACP_LOGIN" "$1" "$PWD"; exit 7',
              'agent',
            ],
            args: const [r"$(touch pwned) 'quoted'"],
            cwd: cwd.path,
          ),
          isWindows: false,
        );
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'HOME': home.path,
            // MonkeyMux runs the provider under a bash/zsh login shell.
            'SHELL': '/bin/bash',
            'PATH': '/usr/bin:/bin',
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 7);
        expect(result.stdout, "it's 1|\$(touch pwned) 'quoted'|${cwd.path}");
        expect(File('${cwd.path}/pwned').existsSync(), isFalse);
      },
      testOn: 'mac-os || linux',
    );

    test('wraps POSIX terminal login with browser shim that emits OSC and cleans up', () async {
      final home = await Directory.systemTemp.createTemp(
        'acp-sign-in-browser-home',
      );
      addTearDown(() => home.delete(recursive: true));
      const nonce = '0123456789abcdef0123456789abcdef';
      final command = buildAcpTerminalAuthCommand(
        launchFor(
          launchArgv: const [
            '/bin/sh',
            '-c',
            r'open -a Safari "https://accounts.x.ai/oauth2/device?user_code=A1B2-C3D4" && printf "DIR=%s\n" "$MONKEYMUX_ACP_BROWSER_DIR"; exit 4',
            'agent',
          ],
          args: const [],
          cwd: home.path,
        ),
        isWindows: false,
        browserNonce: nonce,
      );
      final result = await Process.run(
        '/bin/sh',
        ['-c', command],
        environment: {
          'HOME': home.path,
          'SHELL': '/bin/sh',
          'PATH': '/usr/bin:/bin',
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 4);
      final stdout = result.stdout as String;
      expect(
        stdout,
        contains(
          '\x1b]$acpSignInBrowserOscPrefix$nonce;'
          'https://accounts.x.ai/oauth2/device?user_code=A1B2-C3D4\x07',
        ),
      );
      final dirMatch = RegExp(r'DIR=([^\n]+)').firstMatch(stdout);
      expect(dirMatch, isNotNull);
      expect(Directory(dirMatch!.group(1)!).existsSync(), isFalse);
    }, testOn: 'mac-os || linux');

    test(
      'wraps Windows terminal login with -File browser shim and cleanup',
      () {
        const nonce = '0123456789abcdef0123456789abcdef';
        final command = buildAcpTerminalAuthCommand(
          launchFor(
            launchArgv: const ['grok', 'login', '--device-auth'],
            args: const [],
            cwd: r'C:\repo',
          ),
          isWindows: true,
          browserNonce: nonce,
        );
        expect(command, contains('powershell'));
        final decoded = decodeEncodedPowerShell(command);
        expect(decoded, contains('monkeyssh-browser.ps1'));
        expect(decoded, contains('-File "%~dp0monkeyssh-browser.ps1" %*'));
        expect(decoded, contains('$acpSignInBrowserOscPrefix$nonce;'));
        expect(decoded, contains(r'$env:BROWSER=$__flAuthShimBin;'));
        expect(decoded, contains(r'Remove-Item -LiteralPath $__flAuthShimDir'));
      },
    );

    test(
      'emits open_url wire frames on authBrowserUrls and drops unsafe URLs',
      () async {
        final diagnostics = _DecodeDiagnostics();
        final (:transport, :channel) = await _openHistoryTransport(diagnostics);
        final received = <Uri>[];
        final sub = transport.authBrowserUrls.listen(received.add);
        addTearDown(sub.cancel);

        channel
          ..addText(
            _frame({
              'version': 1,
              'type': 'open_url',
              'bridgeId': _bridgeId,
              'url': 'https://accounts.x.ai/oauth2/device?user_code=TEST-0001',
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'open_url',
              'bridgeId': _bridgeId,
              'url': 'javascript:alert(1)',
            }),
          );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(received, [
          Uri.parse('https://accounts.x.ai/oauth2/device?user_code=TEST-0001'),
        ]);
        expect(transport.supportsPrivateAuthUrlPolling, isFalse);

        late _TestChannel openUrlCapChannel;
        openUrlCapChannel = _TestChannel(
          onWrite: (value) {
            if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
            openUrlCapChannel.addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'capabilities': [monkeyMuxAcpOpenUrlCapability],
                'bridge': _metadata(),
              }),
            );
          },
        );
        final capClient = MockSshClient();
        when(() => capClient.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => openUrlCapChannel.session);
        final capTransport = _bridgeService(diagnostics: diagnostics).connect(
          sessionProvider: () async => _sshSession(capClient),
          bridgeId: _bridgeId,
          providerId: 'grok-build',
          reconnectBackoff: const [],
        );
        addTearDown(capTransport.close);
        await _waitUntil(() => capTransport.isConnected);
        expect(capTransport.supportsPrivateAuthUrlPolling, isTrue);
        final clientHello = _decodeFrame(openUrlCapChannel.writes.first);
        expect(
          clientHello['capabilities'],
          contains(monkeyMuxAcpSessionSetupCapability),
        );
      },
    );

    test('buffers primed session setup behind pending transcript tail until '
        'replay_end', () async {
      final diagnostics = _DecodeDiagnostics();
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
          channel.addText(
            _frame({
                  'version': 1,
                  'type': 'hello',
                  'bridgeId': _bridgeId,
                  'clientId': _otherBridgeId,
                  'canSend': true,
                  'replayMode': 'pending',
                  'capabilities': [
                    monkeyMuxAcpSessionSetupCapability,
                    'transcript_tail',
                  ],
                  'bridge': _metadata(nextSequence: 5, pendingRequestCount: 0),
                }) +
                _frame({
                  'version': 1,
                  'type': 'pending',
                  'bridgeId': _bridgeId,
                  'data': {
                    'jsonrpc': '2.0',
                    'method': 'session/update',
                    'params': {
                      'sessionId': 'session-1',
                      'update': {
                        'sessionUpdate': 'config_option_update',
                        'configOptions': [
                          {
                            'id': 'model',
                            'category': 'model',
                            'type': 'select',
                            'currentValue': 'model-a',
                            'options': [
                              {'value': 'model-a', 'name': 'Model A'},
                              {'value': 'model-b', 'name': 'Model B'},
                            ],
                          },
                        ],
                      },
                    },
                  },
                }) +
                _frame({
                  'version': 1,
                  'type': 'output',
                  'bridgeId': _bridgeId,
                  'data': {
                    'jsonrpc': '2.0',
                    'method': kAcpBridgeSessionSetupMethod,
                    'params': {
                      'sessionId': 'session-1',
                      'configOptions': [
                        {
                          'id': 'model',
                          'category': 'model',
                          'type': 'select',
                          'currentValue': 'model-b',
                          'options': [
                            {'value': 'model-a', 'name': 'Model A'},
                            {'value': 'model-b', 'name': 'Model B'},
                          ],
                        },
                      ],
                    },
                  },
                }) +
                _frame({
                  'version': 1,
                  'type': 'replay_end',
                  'bridgeId': _bridgeId,
                  'replayMode': 'pending',
                }),
          );
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService(diagnostics: diagnostics).connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'antigravity',
        reconnectBackoff: const [],
      );
      addTearDown(transport.close);
      final delivered = <String>[];
      final sub = transport.incomingFrames.listen((frame) {
        final method = frame.message['method'];
        if (method is String) delivered.add(method);
      });
      addTearDown(sub.cancel);
      await _waitUntil(() => delivered.length == 2);
      expect(delivered, ['session/update', kAcpBridgeSessionSetupMethod]);
    });

    test('a fresh replay ends with its marker, which names the conversations '
        'it held from their start', () async {
      Map<String, Object?> says(String session, int length) => {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': session,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'x' * length},
          },
        },
      };
      Map<String, Object?> child({String? state}) => {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': 'session-1',
          'update': {
            'sessionUpdate': 'subagent_update',
            'sessionId': 'child-1',
            if (state != null) 'state': {'state': state},
          },
        },
      };
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
          channel.addText(
            [
                  {
                    'type': 'hello',
                    'clientId': _otherBridgeId,
                    'canSend': true,
                    'replayMode': 'pending',
                    'openSessions': ['session-1'],
                    'bridge': _metadata(
                      nextSequence: 5,
                      pendingRequestCount: 0,
                    ),
                  },
                  {'type': 'output', 'data': child(state: 'running')},
                  {'type': 'pending', 'data': child()},
                  {'type': 'pending', 'data': says('session-1', 1000)},
                  {'type': 'pending', 'data': says('child-1', 2000)},
                  {'type': 'pending', 'data': says('session-2', 9000)},
                  {
                    'type': 'replay_end',
                    'replayMode': 'pending',
                    'wholeSessions': ['session-1'],
                  },
                ]
                .map(
                  (frame) =>
                      _frame({'version': 1, 'bridgeId': _bridgeId, ...frame}),
                )
                .join(),
          );
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [],
      );
      addTearDown(transport.close);
      final replayed = <bool>[];
      var deliveredAtMarker = -1;
      final sub = transport.incomingFrames.listen(
        (frame) => replayed.add(frame.isReplay),
      );
      addTearDown(sub.cancel);
      expect(transport.deliveredWholeConversation('session-1'), isFalse);
      expect(transport.agentHasOpen('session-1'), isFalse);
      expect(transport.replayedBytes('session-1'), 0);

      // The status request sent with the hello is never answered here.
      await transport
          .waitForReplay()
          .then((_) => deliveredAtMarker = replayed.length)
          .timeout(const Duration(seconds: 5));

      expect(deliveredAtMarker, 5);
      expect(transport.deliveredWholeConversation('session-1'), isTrue);
      expect(transport.deliveredWholeConversation('session-2'), isFalse);
      expect(transport.agentHasOpen('session-1'), isTrue);
      expect(transport.agentHasOpen('session-2'), isFalse);
      // Each chat's own, with what its subagents did.
      expect(
        transport.replayedBytes('session-1'),
        inInclusiveRange(3000, 4500),
      );
      expect(
        transport.replayedBytes('session-2'),
        inInclusiveRange(9000, 9500),
      );
      expect(transport.replayedBytes('session-3'), 0);
      expect(transport.handshakeMetadata?.nextSequence, 5);
      // What the subagent does now is not history, and keeps its place in the
      // order the bridge sent.
      expect(replayed, [false, true, true, true, true]);
    });

    group('a conversation kept by the bridge', () {
      Future<({MonkeyMuxAcpTransport transport, _TestChannel channel})> open({
        required List<String> capabilities,
      }) async {
        late _TestChannel channel;
        channel = _TestChannel(
          onWrite: (value) {
            if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
            for (final frame in [
              {
                'type': 'hello',
                'clientId': _otherBridgeId,
                'canSend': true,
                'replayMode': 'pending',
                'capabilities': capabilities,
                'bridge': _metadata(nextSequence: 5, pendingRequestCount: 0),
              },
              {
                'type': 'replay_end',
                'replayMode': 'pending',
                'earlierSessions': ['session-1'],
              },
            ]) {
              channel.addText(
                _frame({'version': 1, 'bridgeId': _bridgeId, ...frame}),
              );
            }
          },
        );
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => channel.session);
        final transport = _bridgeService().connect(
          sessionProvider: () async => _sshSession(client),
          bridgeId: _bridgeId,
          providerId: 'copilot',
          reconnectBackoff: const [],
        );
        addTearDown(transport.close);
        await transport.waitForReplay().timeout(const Duration(seconds: 5));
        return (transport: transport, channel: channel);
      }

      List<Map<String, Object?>> asked(_TestChannel channel) => [
        for (final write in channel.writes)
          if (_decodeFrame(write) case {
            'type': 'history',
            'data': final Map<String, Object?> data,
          })
            data,
      ];

      void answer(_TestChannel channel, Map<String, Object?> data) =>
          channel.addText(
            _frame({
              'version': 1,
              'type': 'history',
              'bridgeId': _bridgeId,
              'data': data,
            }),
          );

      test('is asked for in parts, each with its own answer', () async {
        final (:transport, :channel) = await open(
          capabilities: [monkeyMuxAcpHistoryPagesCapability],
        );
        expect(transport.sendsRewoundHistory, isFalse);
        expect(
          _decodeFrame(channel.writes.first)['capabilities'],
          contains(monkeyMuxAcpHistoryPagesCapability),
        );
        expect(transport.leftEarlierMessages('session-1'), isTrue);
        expect(transport.leftEarlierMessages('session-2'), isFalse);
        expect(transport.pagesHistory, isTrue);

        final index = transport.requestHistory({'op': 'index'});
        final page = transport.requestHistory({'op': 'page', 'before': 7});
        final refs = [for (final request in asked(channel)) request['ref']];
        expect(asked(channel), [
          {'op': 'index', 'ref': refs[0]},
          {'op': 'page', 'before': 7, 'ref': refs[1]},
        ]);
        expect(refs[0], isNot(refs[1]));
        answer(channel, {'ref': 99, 'body': 'nobody asked'});
        answer(channel, {'ref': refs[1], 'body': 'the page'});
        answer(channel, {'ref': refs[0], 'body': 'the index'});
        expect(await page, 'the page');
        expect(await index, 'the index');
        expect(transport.isConnected, isTrue);

        final refused = transport.requestHistory({'op': 'index'});
        answer(channel, {'ref': asked(channel).last['ref']});
        await expectLater(refused, throwsFormatException);
        expect(transport.isConnected, isTrue);
      });

      test('is not waited for once the connection is gone', () async {
        final (:transport, :channel) = await open(
          capabilities: [
            monkeyMuxAcpHistoryPagesCapability,
            monkeyMuxAcpHistoryRewindsCapability,
          ],
        );
        expect(transport.sendsRewoundHistory, isTrue);
        final page = expectLater(
          transport.requestHistory({'op': 'page', 'before': 7}),
          throwsA(isA<AcpTransportClosedException>()),
        );
        await channel.remoteClose();
        await page.timeout(const Duration(seconds: 5));
        await expectLater(
          transport.requestHistory({'op': 'index'}),
          throwsA(isA<AcpTransportClosedException>()),
        );
      });

      test('is not asked for where an older helper runs', () async {
        final (:transport, :channel) = await open(capabilities: const []);
        expect(transport.pagesHistory, isFalse);
        await expectLater(
          transport.requestHistory({'op': 'index'}),
          throwsA(isA<AcpTransportClosedException>()),
        );
        expect(asked(channel), isEmpty);
      });
    });
  });

  // The MonkeyMux orchestrator builds the same launch for the native ACP
  // windows it opens (orchestratorPosixLaunchPrefix); its Go test reads the
  // same fixture, so a change here has to be made there too.
  test('starts every POSIX provider command with the shared launch prefix', () {
    final fixture = jsonDecode(
      File('remote/monkeymux/testdata/acp_posix_launch_prefix.json')
          .readAsStringSync(),
    ) as Map<String, Object?>;
    final prefix = fixture['posixLaunchPrefix']! as String;

    final command = buildMonkeyMuxAcpProviderCommand(const [
      '/usr/local/bin/claude-agent-acp',
    ], isWindows: false);

    expect(command, startsWith(prefix));
    expect(
      command.substring(prefix.length),
      "exec '/usr/local/bin/claude-agent-acp'",
    );
  });

  test('quotes exact provider argv on POSIX and Windows', () {
    final posix = buildMonkeyMuxAcpProviderCommand(const [
      'copilot',
      '--acp',
      "quote'value",
      'space value',
    ], isWindows: false);
    expect(posix, contains('. ~/.zprofile'));
    expect(posix, contains('. ~/.zshrc'));
    expect(posix, contains('. ~/.bashrc'));
    expect(posix, contains(r'$HOME/.opencode/bin'));
    expect(posix, contains(r'$HOME/.local/bin'));
    expect(
      posix,
      endsWith(r"exec 'copilot' '--acp' 'quote'\''value' 'space value'"),
    );

    final windows = buildMonkeyMuxAcpProviderCommand(const [
      r'C:\Program Files\Copilot\copilot.exe',
      '--acp',
      "a'b",
      'x y',
    ], isWindows: true);
    final script = decodeEncodedPowerShell(windows);
    expect(script, contains(powerShellProfilePathPreamble));
    expect(
      script,
      contains(r"$__flAcpExe='C:\Program Files\Copilot\copilot.exe'"),
    );
    expect(script, contains(r"$__flAcpArgs=@('--acp','a''b','x y')"));
    expect(script, contains(r'& $__flAcpExe @__flAcpArgs'));
  });

  test(
    'Muse Windows chat resolves the native binary without changing argv',
    () {
      final command = buildMonkeyMuxAcpProviderCommand(
        const ['npx', '--yes', '@bex-co/muse-code-acp@0.11.0'],
        isWindows: true,
        providerId: AcpBuiltinProviderIds.museCode,
      );
      expect(command.length, lessThan(8192));
      final script = decodeEncodedPowerShell(command);
      expect(
        script,
        contains(
          r'if([string]::IsNullOrWhiteSpace($env:MUSE_CODE_EXECUTABLE)){',
        ),
      );
      expect(script, contains("'.muse-version'"));
      expect(script, contains(r'("muse-bin-"+$__flMuseVersion+".exe")'));
      expect(script, contains(r'$env:MUSE_CODE_EXECUTABLE=$__flMuseBinary'));
      expect(script, contains(r"$__flAcpExe='npx'"));
      expect(
        script,
        contains(r"$__flAcpArgs=@('--yes','@bex-co/muse-code-acp@0.11.0')"),
      );
      expect(script, isNot(contains('MUSE_SYNC_UPDATE')));
      final other = decodeEncodedPowerShell(
        buildMonkeyMuxAcpProviderCommand(const [
          'copilot',
          '--acp',
        ], isWindows: true),
      );
      expect(other, isNot(contains('MUSE_CODE_EXECUTABLE')));
    },
  );

  test('ACP providers inherit or default TERM_PROGRAM', () {
    const argv = ['agy', 'acp'];
    // A value from the user's profile wins; the default is set only when
    // TERM_PROGRAM is missing, and it lands before the exec.
    const preamble =
        r'[ -n "${TERM_PROGRAM-}" ] || export TERM_PROGRAM=MonkeySSH; ';
    for (final providerId in [
      AcpBuiltinProviderIds.antigravity,
      AcpBuiltinProviderIds.copilotCli,
      null,
    ]) {
      final posix = buildMonkeyMuxAcpProviderCommand(
        argv,
        isWindows: false,
        providerId: providerId,
      );
      expect(posix, contains(preamble));
      expect(
        posix.indexOf(preamble),
        lessThan(posix.indexOf("exec 'agy' 'acp'")),
      );
    }
    final windows = decodeEncodedPowerShell(
      buildMonkeyMuxAcpProviderCommand(
        argv,
        isWindows: true,
        providerId: AcpBuiltinProviderIds.antigravity,
      ),
    );
    expect(
      windows,
      contains(
        r'if([string]::IsNullOrEmpty($env:TERM_PROGRAM)){ '
        r"$env:TERM_PROGRAM='MonkeySSH' };",
      ),
    );
  });

  test('Claude adapter probes after profile selection on both platforms', () {
    for (final argv in [
      acpClaudeAgentProvider.launchCommand.argv,
      acpClaudeAgentProvider.adapterFallbackCommand!.argv,
    ]) {
      for (final windows in [false, true]) {
        final command = decodeEncodedPowerShell(
          buildMonkeyMuxAcpProviderCommand(
            argv,
            isWindows: windows,
            providerId: acpClaudeAgentProvider.id,
            environment: const {'CLAUDE_CONFIG_DIR': 'selected-profile'},
          ),
        );
        final probe = command.indexOf('acp claude-probe');
        expect(command, contains('MONKEYMUX_CLAUDE_PROBE'));
        expect(command, contains('selected-profile'));
        expect(probe, greaterThan(command.indexOf('selected-profile')));
        expect(
          probe,
          lessThan(
            command.indexOf(
              windows
                  ? r'& $__flAcpExe'
                  : 'exec ${shellEscapePosix(argv.first)}',
            ),
          ),
        );
        expect(command, isNot(contains('--chrome')));
      }
    }
  });

  group('Codex adapter launch environment', () {
    const posixDefault =
        r'''[ -n "${NO_BROWSER+x}" ] || NO_BROWSER='1'; export NO_BROWSER; ''';
    const windowsDefault =
        r"if($null -eq $env:NO_BROWSER){ $env:NO_BROWSER='1' };";
    final launches = [
      acpCodexProvider.launchCommand.argv,
      const ['/Users/demo/.npm-global/bin/codex-acp'],
      acpCodexProvider.adapterFallbackCommand!.argv,
    ];

    test('sets defaults for installed and npx adapters on POSIX', () {
      for (final argv in launches) {
        final posix = buildMonkeyMuxAcpProviderCommand(
          argv,
          isWindows: false,
          providerId: AcpBuiltinProviderIds.codex,
        );
        expect(posix, contains(posixDefault), reason: '$argv');
        expect(posix, contains('CODEX_PATH'), reason: '$argv');
        // After the profile, so a value the user exported there wins, and
        // before the exec.
        expect(
          posix.indexOf(posixDefault),
          greaterThan(posix.indexOf('. ~/.zprofile')),
        );
        expect(
          posix.indexOf(posixDefault),
          lessThan(posix.indexOf('exec ${shellEscapePosix(argv.first)}')),
        );
      }
    });

    test('sets defaults for installed and npx adapters on Windows', () {
      for (final argv in launches) {
        final windows = decodeEncodedPowerShell(
          buildMonkeyMuxAcpProviderCommand(
            argv,
            isWindows: true,
            providerId: AcpBuiltinProviderIds.codex,
          ),
        );
        expect(windows, contains(windowsDefault), reason: '$argv');
        expect(windows, contains(r'if($null -eq $env:CODEX_PATH)'));
        expect(
          windows,
          contains('Get-Command codex -CommandType Application '),
        );
        expect(windows, contains(r'$env:CODEX_PATH=$__flCodex.Path'));
        expect(
          windows.indexOf(windowsDefault),
          lessThan(windows.indexOf(r'& $__flAcpExe @__flAcpArgs')),
        );
      }
    });

    test('leaves other providers alone', () {
      for (final providerId in [
        ...acpBuiltinProviders
            .map((provider) => provider.id)
            .where((id) => id != AcpBuiltinProviderIds.codex),
        'custom:codex-acp',
        null,
      ]) {
        for (final isWindows in const [false, true]) {
          final command = decodeEncodedPowerShell(
            buildMonkeyMuxAcpProviderCommand(
              const ['codex-acp'],
              isWindows: isWindows,
              providerId: providerId,
            ),
          );
          expect(command, isNot(contains('NO_BROWSER')), reason: providerId);
          expect(command, isNot(contains('CODEX_PATH')), reason: providerId);
        }
      }
    });

    test('a sign-in method environment overrides the default', () {
      final posix = buildMonkeyMuxAcpProviderCommand(
        const ['codex-acp'],
        isWindows: false,
        providerId: AcpBuiltinProviderIds.codex,
        environment: const {'NO_BROWSER': ''},
      );
      expect(
        posix.indexOf("export NO_BROWSER=''; "),
        lessThan(posix.indexOf(posixDefault)),
      );
      final windows = decodeEncodedPowerShell(
        buildMonkeyMuxAcpProviderCommand(
          const ['codex-acp'],
          isWindows: true,
          providerId: AcpBuiltinProviderIds.codex,
          environment: const {'NO_BROWSER': '0'},
        ),
      );
      expect(
        windows.indexOf(r"$env:NO_BROWSER='0';"),
        lessThan(windows.indexOf(windowsDefault)),
      );
    });

    test('uses the host CLI unless CODEX_PATH was set', () async {
      final home = await Directory.systemTemp.createTemp("acp codex's home ");
      addTearDown(() => home.delete(recursive: true));
      final bin = await Directory('${home.path}/bin').create();
      final cli = File('${bin.path}/codex');
      // A relative PATH entry must not pick up a project-local executable.
      await Link('${home.path}/codex').create('/bin/sh');
      await cli.writeAsString('#!/bin/sh\nexit 1\n');
      Future<String> run({
        String? inherited,
        String profile = '',
        String? override,
      }) async {
        await File('${home.path}/.profile').writeAsString(profile);
        final command = buildMonkeyMuxAcpProviderCommand(
          const ['/bin/sh', '-c', r'printf %s "${CODEX_PATH-unset}"'],
          isWindows: false,
          providerId: AcpBuiltinProviderIds.codex,
          // Isolate the lookup even on machines with a system-wide Codex.
          environment: {'PATH': '.:${bin.path}', 'CODEX_PATH': ?override},
        );
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          workingDirectory: home.path,
          environment: {
            'HOME': home.path,
            'CODEX_PATH': ?inherited,
            ...hostScriptShell,
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result.stdout as String;
      }

      expect(await run(), 'unset');
      final chmod = await Process.run('/bin/chmod', ['+x', cli.path]);
      expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
      expect(await run(), cli.path);
      expect(await run(inherited: '/other/codex'), '/other/codex');
      expect(await run(profile: 'CODEX_PATH="custom path"\n'), 'custom path');
      expect(await run(inherited: ''), '');
      expect(await run(override: '/explicit/codex'), '/explicit/codex');
      await cli.delete();
      expect(await run(), 'unset');
    }, testOn: 'mac-os || linux');

    test('keeps NO_BROWSER when set, even an empty value', () async {
      final home = await Directory.systemTemp.createTemp('acp-no-browser');
      addTearDown(() => home.delete(recursive: true));
      final command = buildMonkeyMuxAcpProviderCommand(
        const [
          '/bin/sh',
          '-c',
          r'printf "%s|%s" "${NO_BROWSER-unset}" "${NO_BROWSER+set}"',
        ],
        isWindows: false,
        providerId: AcpBuiltinProviderIds.codex,
      );
      Future<String> run({String? inherited, String profile = ''}) async {
        await File('${home.path}/.profile').writeAsString(profile);
        final result = await Process.run(
          '/bin/bash',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'SHELL': '/bin/bash',
            'PATH': '/usr/bin:/bin',
            'NO_BROWSER': ?inherited,
          },
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result.stdout as String;
      }

      expect(await run(), '1|set');
      expect(await run(inherited: '0'), '0|set');
      expect(await run(inherited: ''), '|set');
      expect(await run(profile: 'export NO_BROWSER=no\n'), 'no|set');
      // A profile assignment without export still reaches the adapter.
      expect(await run(profile: 'NO_BROWSER=no\n'), 'no|set');
      expect(await run(profile: 'NO_BROWSER=\n'), '|set');
    }, testOn: 'mac-os || linux');
  });

  test('Cursor ACP leaves credential handling to Cursor', () {
    final cursor = buildMonkeyMuxAcpProviderCommand(const [
      '/Users/demo/.local/bin/cursor-agent',
      'acp',
    ], isWindows: false);
    expect(cursor, isNot(contains('AGENT_CLI_CREDENTIAL_STORE')));
    expect(cursor, isNot(contains('cursor-access-token')));
    expect(cursor, isNot(contains('CURSOR_API_KEY')));
    expect(cursor, isNot(contains('security find-generic-password')));
    expect(
      cursor,
      contains("exec '/Users/demo/.local/bin/cursor-agent' 'acp'"),
    );
  });

  test(
    'starts every ACP provider through the active MonkeyMux server context',
    () async {
      final client = MockSshClient();
      final session = _sshSession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final mux = _MockMonkeyMuxService();
      when(
        () => mux.startAcpBridge(
          session,
          'work',
          providerId: any(named: 'providerId'),
          nativeAcpDefaultStore: any(named: 'nativeAcpDefaultStore'),
          provider: any(named: 'provider'),
          command: any(named: 'command'),
          cwd: any(named: 'cwd'),
          priority: any(named: 'priority'),
        ),
      ).thenAnswer(
        (_) async => TerminalClientCommandResult(
          output: _frame({
            'version': 1,
            'type': 'started',
            'bridgeId': _bridgeId,
            'windowId': '@7',
          }),
        ),
      );
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'darwin-arm64',
            version: 'test',
          ),
        ),
        monkeyMuxService: mux,
      );
      const launches = [
        (
          providerId: 'builtin:antigravity-acp',
          label: 'Antigravity',
          argv: ['/opt/bin/agy', 'acp'],
          executable: '/opt/bin/agy',
        ),
        (
          providerId: 'builtin:codex-acp',
          label: 'Overridden Codex',
          argv: ['env', 'CODEX_HOME=/other', 'codex-acp'],
          executable: 'codex-acp',
        ),
        (
          providerId: 'builtin:cursor-agent-acp',
          label: 'Cursor Agent',
          argv: ['/Users/demo/.local/bin/cursor-agent', 'acp'],
          executable: '/Users/demo/.local/bin/cursor-agent',
        ),
        (
          providerId: 'builtin:claude-agent-acp',
          label: 'Claude Code',
          argv: [
            'npx',
            '--yes',
            '@agentclientprotocol/claude-agent-acp@0.100.0',
          ],
          executable: 'npx',
        ),
        (
          providerId: 'builtin:opencode',
          label: 'OpenCode',
          argv: ['opencode', 'acp'],
          executable: 'opencode',
        ),
        (
          providerId: 'builtin:hermes-acp',
          label: 'Hermes',
          argv: ['hermes', '--profile', 'work', 'acp'],
          executable: 'hermes',
        ),
        (
          providerId: 'builtin:openclaw-acp',
          label: 'OpenClaw',
          argv: ['openclaw', '--profile', 'ops', 'acp'],
          executable: 'openclaw',
        ),
        (
          providerId: 'custom:test-provider',
          label: 'Custom provider',
          argv: ['/opt/tools/custom-acp', '--stdio'],
          executable: '/opt/tools/custom-acp',
        ),
      ];

      for (final launch in launches) {
        final result = await service.start(
          session: session,
          providerId: launch.providerId,
          providerLabel: launch.label,
          launchArgv: launch.argv,
          cwd: '/home/demo/project',
        );
        expect(result.bridgeId, _bridgeId);
        expect(result.windowId, '@7');
      }

      for (final launch in launches) {
        final command =
            verify(
                  () => mux.startAcpBridge(
                    session,
                    'work',
                    providerId: launch.providerId,
                    nativeAcpDefaultStore: const {
                      'builtin:cursor-agent-acp',
                      'builtin:opencode',
                      'builtin:antigravity-acp',
                    }.contains(launch.providerId),
                    provider: launch.label,
                    command: captureAny(named: 'command'),
                    cwd: '/home/demo/project',
                    priority: any(named: 'priority'),
                  ),
                ).captured.single
                as String;
        expect(command, contains('exec'));
        expect(command, contains(launch.executable));
      }
      verifyNever(
        () => mux.runClientCommand(
          session,
          any(),
          any(),
          priority: any(named: 'priority'),
        ),
      );
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    },
  );

  test(
    'a cold native window shares one workspace channel for launch and metadata',
    () async {
      final client = MockSshClient();
      final session = _sshSession(client, connectionId: 1705)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final installer = _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/bin/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
      );
      final mux = MonkeyMuxService(installer: installer);
      final bridge = MonkeyMuxAcpBridgeService(
        installer: installer,
        monkeyMuxService: mux,
      );
      final opening = Completer<SSHSession>();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) => opening.future);
      // Two callers arrive before the workspace watcher has connected.
      final executables = loadAcpRemoteExecutables(session, monkeyMux: mux);
      final bridges = bridge.list(session);
      late final _TestChannel control;
      control = _TestChannel(
        onWrite: (line) {
          final request = jsonDecode(line) as Map<String, Object?>;
          final command = request['command'] as String?;
          final String data;
          if (request['type'] == 'start_acp_bridge') {
            data = _frame({
              'version': 1,
              'type': 'started',
              'bridgeId': _bridgeId,
            });
          } else {
            expect(request['type'], 'run_command');
            if (command!.contains('command -v')) {
              data = 'opencode\u001f/bin/opencode\n';
            } else if (command.contains('list')) {
              data = _frame({
                'version': 1,
                'type': 'list',
                'bridges': [_metadata()],
              });
            } else if (command.contains('status')) {
              data = _frame({
                'version': 1,
                'type': 'status',
                'bridge': _metadata(),
              });
            } else {
              expect(command, contains('stop'));
              data = _frame({
                'version': 1,
                'type': 'stopping',
                'bridgeId': _bridgeId,
              });
            }
          }
          control.addText(
            _frame({
              'id': request['id'],
              'type': 'command_output',
              'status': 'ok',
              'data': data,
              // Like the real server, a zero exit code is omitted.
            }),
          );
        },
      );
      opening.complete(control.session);
      addTearDown(() => mux.clearCache(session.connectionId));
      expect((await executables)['opencode'], '/bin/opencode');
      expect((await bridges).single.id, _bridgeId);
      final started = await bridge.start(
        session: session,
        providerId: 'builtin:opencode',
        providerLabel: 'OpenCode',
        launchArgv: ['/bin/opencode', 'acp'],
        cwd: '~',
      );
      expect(started.bridgeId, _bridgeId);
      expect((await bridge.status(session, _bridgeId)).id, _bridgeId);
      await bridge.stop(session, _bridgeId);
      final commands = verify(
        () => client.execute(captureAny(), pty: any(named: 'pty')),
      ).captured;
      expect(commands, [contains('control')]);
      await control.remoteClose();
    },
  );

  for (final workspace in [true, false]) {
    test(
      'revoked share cannot dispatch an agent after SSH setup (workspace=$workspace)',
      () async {
        final installer = _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/bin/monkeymux',
            platform: 'darwin-arm64',
            version: 'test',
          ),
        );
        final client = MockSshClient();
        final session = _sshSession(client, connectionId: 1799);
        final mux = MonkeyMuxService(installer: installer);
        final service = MonkeyMuxAcpBridgeService(
          installer: installer,
          monkeyMuxService: mux,
        );
        final ready = Completer<void>();
        final release = Completer<void>();
        final control = _TestChannel();
        var revoked = false;
        final slots = <Future<void>>[];
        if (workspace) {
          session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((_) async {
                ready.complete();
                await release.future;
                return control.session;
              });
        } else {
          for (var i = 0; i < 2; i++) {
            slots.add(session.runQueuedExec(() => release.future));
          }
          await pumpEventQueue();
          ready.complete();
        }
        addTearDown(() {
          if (!release.isCompleted) release.complete();
          mux.clearCache(session.connectionId);
        });
        final starting = service.start(
          session: session,
          providerId: 'builtin:opencode',
          providerLabel: 'OpenCode',
          launchArgv: const ['/bin/opencode', 'acp'],
          cwd: '/repo',
          cancelled: () => revoked,
        );
        await ready.future.timeout(const Duration(seconds: 4));
        await pumpEventQueue();
        expect(installer.ensureCount, greaterThan(0));
        revoked = true;
        release.complete();
        await expectLater(
          starting,
          throwsA(
            anyOf(
              isA<MonkeyMuxInstallException>(),
              isA<MonkeyMuxAcpBridgeException>(),
            ),
          ),
        );
        await Future.wait(slots);
        expect(
          control.writes.map(utf8.decode).join(),
          isNot(contains('start_acp_bridge')),
        );
        if (!workspace) {
          verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
        }
        await control.remoteClose();
      },
    );
  }

  test(
    'rejects an already cancelled waiting stop before opening SSH',
    () async {
      final installer = _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/bin/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
      );
      await expectLater(
        MonkeyMuxAcpBridgeService(installer: installer).stop(
          _sshSession(MockSshClient()),
          _bridgeId,
          waitForExit: true,
          cancelled: () => true,
        ),
        throwsA(isA<MonkeyMuxAcpBridgeException>()),
      );
      expect(installer.ensureCount, 0);
    },
  );

  test('a revoked share cannot send a stop after helper setup', () async {
    final gate = Completer<void>();
    final entered = Completer<void>();
    final installer = _FakeInstaller(
      const MonkeyMuxInstallation(
        executablePath: '/bin/monkeymux',
        platform: 'darwin-arm64',
        version: 'test',
      ),
      onEnsureInstalled: (_) {
        entered.complete();
        return gate.future;
      },
    );
    final client = MockSshClient();
    var revoked = false;
    final stopping = MonkeyMuxAcpBridgeService(installer: installer)
        .stop(_sshSession(client), _bridgeId, cancelled: () => revoked);
    await entered.future;
    revoked = true;
    gate.complete();
    await expectLater(stopping, throwsA(isA<MonkeyMuxAcpBridgeException>()));
    verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
  });

  test('a start names the session it is for, and says when a bridge was '
      'already running it', () async {
    final installer = _FakeInstaller(
      const MonkeyMuxInstallation(
        executablePath: '/bin/monkeymux',
        platform: 'darwin-arm64',
        version: 'test',
      ),
    );

    // Through the workspace's server.
    final client = MockSshClient();
    final session = _sshSession(client, connectionId: 1706)
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'work';
    final mux = MonkeyMuxService(installer: installer);
    final requests = <Map<String, Object?>>[];
    late final _TestChannel control;
    control = _TestChannel(
      onWrite: (line) {
        final request = jsonDecode(line) as Map<String, Object?>;
        if (request['type'] != 'start_acp_bridge') return;
        requests.add(request);
        control.addText(
          _frame({
            'id': request['id'],
            'type': 'command_output',
            'status': 'ok',
            'data': _frame({
              'version': 1,
              'type': 'started',
              'bridgeId': _bridgeId,
              'existing': true,
            }),
          }),
        );
      },
    );
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => control.session);
    addTearDown(() => mux.clearCache(session.connectionId));
    Future<MonkeyMuxAcpBridgeStartResult> start(
      MonkeyMuxAcpBridgeService service,
      SshSession session,
      String? resumeSessionId,
    ) => service.start(
      session: session,
      providerId: 'builtin:opencode',
      providerLabel: 'OpenCode',
      launchArgv: const ['/bin/opencode', 'acp'],
      cwd: '/home/demo/project',
      resumeSessionId: resumeSessionId,
    );
    final viaServer = MonkeyMuxAcpBridgeService(
      installer: installer,
      monkeyMuxService: mux,
    );

    expect((await start(viaServer, session, 'session-1')).existing, isTrue);
    expect(requests.last['resumeSessionId'], 'session-1');
    // A start that named no session started what it is answered with.
    expect((await start(viaServer, session, null)).existing, isFalse);
    expect(requests.last, isNot(contains('resumeSessionId')));
    expect(requests.map((r) => r['background']), [true, true]);
    await control.remoteClose();

    // With no workspace, through the helper's command line.
    final bareClient = MockSshClient();
    final commands = <String>[];
    when(() => bareClient.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((invocation) async {
          commands.add(invocation.positionalArguments.single as String);
          final channel = _TestChannel();
          scheduleMicrotask(() async {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'started',
                'bridgeId': _bridgeId,
                'existing': true,
              }),
            );
            await channel.remoteClose();
          });
          return channel.session;
        });
    final bare = MonkeyMuxAcpBridgeService(installer: installer);
    final bareSession = _sshSession(bareClient);

    expect((await start(bare, bareSession, 'session-1')).existing, isTrue);
    expect(commands.last, contains("'--resume-session' 'session-1'"));
    expect((await start(bare, bareSession, null)).existing, isFalse);
    expect(commands.last, isNot(contains('--resume-session')));
  });

  test('a start the server refuses says what it refused', () async {
    final installer = _FakeInstaller(
      const MonkeyMuxInstallation(
        executablePath: '/bin/monkeymux',
        platform: 'darwin-arm64',
        version: 'test',
      ),
    );
    final client = MockSshClient();
    final session = _sshSession(client, connectionId: 1707)
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'work';
    final mux = MonkeyMuxService(installer: installer);
    var refusal = '';
    late final _TestChannel control;
    control = _TestChannel(
      onWrite: (line) {
        final request = jsonDecode(line) as Map<String, Object?>;
        if (request['type'] != 'start_acp_bridge') return;
        control.addText(
          _frame({
            'id': request['id'],
            'type': 'error',
            'status': 'error',
            'error': refusal,
          }),
        );
      },
    );
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => control.session);
    addTearDown(() => mux.clearCache(session.connectionId));
    final diagnostics = RecordingDiagnosticsLogger();
    RecordedDiagnosticsEvent lastFailure() =>
        diagnostics.events.lastWhere((e) => e.message == 'start_failed');
    final service = MonkeyMuxAcpBridgeService(
      installer: installer,
      monkeyMuxService: mux,
      diagnostics: diagnostics,
    );
    Future<MonkeyMuxAcpBridgeException> refused(String message) async {
      refusal = message;
      try {
        await service.start(
          session: session,
          providerId: 'builtin:opencode',
          providerLabel: 'OpenCode',
          launchArgv: const ['/bin/opencode', 'acp'],
          cwd: '/home/demo/gone',
        );
      } on MonkeyMuxAcpBridgeException catch (error) {
        return error;
      }
      fail('The start was not refused.');
    }

    final missing = await refused('working directory is unavailable');
    expect(missing.kind, MonkeyMuxAcpBridgeErrorKind.startRefused);
    expect(missing.startRefusal, MonkeyMuxAcpStartRefusal.workingDirectory);
    expect(lastFailure().fields['refusal'], 'workingDirectory');

    final timeout = await refused('ACP bridge did not start');
    expect(timeout.startRefusal, MonkeyMuxAcpStartRefusal.bridgeTimeout);
    expect(lastFailure().fields['refusal'], 'bridgeTimeout');

    final failed = await refused('unable to start ACP provider');
    expect(failed.startRefusal, MonkeyMuxAcpStartRefusal.providerStart);
    expect(lastFailure().fields['refusal'], 'providerStart');

    // What the server said is not kept: it can name a path.
    final unknown = await refused('listen unix /home/demo/.run/x.sock: bind');
    expect(unknown.startRefusal, MonkeyMuxAcpStartRefusal.other);
    expect(unknown.message, isNot(contains('/home/demo')));
    expect(lastFailure().fields['refusal'], 'other');
    expect(lastFailure().searchableText, isNot(contains('/home/demo')));

    expect(
      (await refused(monkeyMuxCursorKeychainLockedMessage)).kind,
      MonkeyMuxAcpBridgeErrorKind.keychainLocked,
    );
    await control.remoteClose();
  });

  test(
    'project workspace switch during helper setup cancels the start',
    () async {
      final session = _sshSession(MockSshClient())
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'api';
      final mux = _MockMonkeyMuxService();
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'darwin-arm64',
            version: 'test',
          ),
          onEnsureInstalled: (session) async {
            session.remoteMuxSessionName = 'docs';
          },
        ),
        monkeyMuxService: mux,
      );
      await expectLater(
        service.start(
          session: session,
          providerId: 'builtin:copilot-cli',
          providerLabel: 'Copilot',
          launchArgv: const ['copilot', '--acp'],
          cwd: '/repo',
        ),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          ),
        ),
      );
      session.remoteMuxSessionName = 'api';
      await expectLater(
        service.promoteWindow(
          session: session,
          windowId: '@3',
          providerId: 'builtin:copilot-cli',
          providerLabel: 'Copilot',
          launchArgv: const ['copilot', '--acp'],
          cwd: '/repo',
        ),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          ),
        ),
      );
      verifyZeroInteractions(mux);
    },
  );

  test('maps Cursor keychain lock from active MonkeyMux server', () async {
    final client = MockSshClient();
    final session = _sshSession(client)
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'work';
    final mux = _MockMonkeyMuxService();
    when(
      () => mux.startAcpBridge(
        session,
        'work',
        providerId: any(named: 'providerId'),
        nativeAcpDefaultStore: any(named: 'nativeAcpDefaultStore'),
        provider: any(named: 'provider'),
        command: any(named: 'command'),
        cwd: any(named: 'cwd'),
        priority: any(named: 'priority'),
      ),
    ).thenThrow(
      const MonkeyMuxInstallException(monkeyMuxCursorKeychainLockedMessage),
    );
    final service = MonkeyMuxAcpBridgeService(
      installer: _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/home/demo/.monkeyssh/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
      ),
      monkeyMuxService: mux,
    );

    await expectLater(
      service.start(
        session: session,
        providerId: 'builtin:cursor-agent-acp',
        providerLabel: 'Cursor Agent',
        launchArgv: const ['cursor-agent', 'acp'],
        cwd: '/home/demo/project',
      ),
      throwsA(
        isA<MonkeyMuxAcpBridgeException>().having(
          (error) => error.kind,
          'kind',
          MonkeyMuxAcpBridgeErrorKind.keychainLocked,
        ),
      ),
    );
  });

  test('probes adapters through interactive POSIX and Windows profiles', () {
    final posix = buildMonkeyMuxAcpExecutableProbeCommand(const {
      'npx',
      'claude-agent-acp',
    });
    expect(posix, contains(r'SH="${SHELL:-/bin/sh}"'));
    expect(posix, contains(r'"$SH" -ic'));
    expect(posix, contains('claude-agent-acp npx'));
    expect(posix, contains('. ~/.zshrc'));

    final windows = buildMonkeyMuxAcpWindowsExecutableProbeScript(const {
      'npx',
      'claude-agent-acp',
    });
    expect(windows, contains(powerShellProfilePathPreamble));
    expect(windows, contains("'claude-agent-acp','npx'"));
    expect(windows, contains('-CommandType Application,ExternalScript'));
  });

  test('parses adapter probe output through the requested allowlist', () {
    expect(
      parseMonkeyMuxAcpExecutableProbeOutput(
        'profile chatter\n'
        'claude-agent-acp\u001f/Users/demo/bin/claude-agent-acp\n'
        'npx\u001f/opt/homebrew/bin/npx\n'
        'npx\u001fnpx\n'
        'unrequested\u001f/usr/bin/unrequested\n',
        const {'claude-agent-acp', 'npx'},
      ),
      {
        'claude-agent-acp': '/Users/demo/bin/claude-agent-acp',
        'npx': '/opt/homebrew/bin/npx',
      },
    );
    expect(
      parseMonkeyMuxAcpExecutableProbeOutput(
        'npx\u001fC:/Program Files/nodejs/npx.cmd\n'
        'pi-acp\u001f/Users/Demo User/bin/not-pi\n',
        const {'npx', 'pi-acp'},
      ),
      {'npx': 'C:/Program Files/nodejs/npx.cmd'},
    );
    final parsed = parseMonkeyMuxAcpExecutableProbeResult(
      'muse\u001f/opt/My Tools/muse\u001foverride\n'
      'npx\u001f/opt/homebrew/bin/npx\n'
      'claude-agent-acp\u001f/usr/bin/claude-agent-acp\u001funknown\n',
      const {'muse', 'npx', 'claude-agent-acp'},
      dependencyNames: const {'muse'},
    );
    expect(parsed.paths, {
      'muse': '/opt/My Tools/muse',
      'npx': '/opt/homebrew/bin/npx',
    });
    expect(parsed.overrides, {'muse'});
    expect(
      () => buildMonkeyMuxAcpExecutableProbeCommand(const {'npx; unsafe'}),
      throwsArgumentError,
    );
    expect(
      parseMonkeyMuxAcpExecutableProbeOutput(
        'grok\u001f/Users/demo/.grok/bin/grok\n'
        'agent\u001f/Users/demo/.grok/bin/agent\n'
        'cursor-agent\u001fC:/Users/demo/.grok/bin/agent-host.exe\n',
        const {'grok', 'agent', 'cursor-agent'},
      ),
      {'grok': '/Users/demo/.grok/bin/grok'},
    );
    expect(
      buildMonkeyMuxAcpExecutableProbeCommand(const {'cursor-agent', 'agent'}),
      contains('agent-host'),
    );
    expect(
      buildMonkeyMuxAcpWindowsExecutableProbeScript(const {
        'cursor-agent',
        'agent',
      }),
      allOf(
        contains('function __flIsGrok'),
        contains('agent-host'),
        contains(
          r'Get-Command -Name $__flName -All -CommandType Application,ExternalScript',
        ),
        contains(r"$__flAlt=$__flCand -replace '\.ps1$',$__flExt"),
        contains(r"if($__flPath -ne '' -and $__flShadowed){$__flSrc="),
      ),
    );
  });

  test(
    'Windows ACP executable probe fits within cmd.exe command-length limit',
    () async {
      final capturedCommands = <String>[];
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        capturedCommands.add(invocation.positionalArguments.single as String);
        final channel = _TestChannel();
        scheduleMicrotask(() async {
          channel.addText(
            'cursor-agent\u001fC:/Users/dev/AppData/Local/cursor-agent/cursor-agent.cmd\u001foverride\n'
            '$acpExecutableProbeCompleteMarker\n',
          );
          await channel.remoteClose();
        });
        return channel.session;
      });
      final session = _sshSession(client, connectionId: 1851, windows: true);

      final result = await loadAcpRemoteExecutableProbeResult(session);

      expect(capturedCommands, hasLength(1));
      final command = capturedCommands.single;
      // Windows OpenSSH runs exec commands via `cmd.exe /c`, which rejects
      // command lines longer than 8,191 characters.
      expect(command.length, lessThanOrEqualTo(8191));
      final script = decodeEncodedPowerShell(command);
      expect(script, contains("'cursor-agent'"));
      expect(script, contains("'agent'"));
      expect(script, contains('MUSE_CODE_EXECUTABLE'));
      expect(script, contains('function __flIsGrok'));
      expect(script, contains(acpExecutableProbeCompleteMarker));
      expect(result.paths, {
        'cursor-agent':
            'C:/Users/dev/AppData/Local/cursor-agent/cursor-agent.cmd',
      });
      expect(result.overrides, {'cursor-agent'});

      // Also verify direct encoding with the full built-in executable list and
      // Muse override stays well below the cmd.exe limit.
      final allBuiltinExecutables = <String>{
        for (final provider in acpBuiltinProviders) ...[
          ...provider.executableProbe.candidateExecutableNames,
          ...provider.executableProbe.requiredExecutableNames,
          if (provider.adapterFallbackCommand case final fallback?)
            fallback.executable,
        ],
        'npm',
      };
      final allOverrideVars = <String, String>{
        for (final provider in acpBuiltinProviders)
          ...provider.executableProbe.executableOverrideEnvironmentVariables,
      };
      final directCommand = buildCompactWindowsPowerShellCommand(
        buildMonkeyMuxAcpWindowsExecutableProbeScript(
          allBuiltinExecutables,
          overrideVariables: allOverrideVars,
        ),
      );
      expect(directCommand.length, lessThanOrEqualTo(8191));
    },
  );

  test('ACP executable probe continues past Grok aliases to find coexisting Cursor and marks shadowed hits', () async {
    if (Platform.isWindows) return;
    final shells = ['/bin/bash', if (File('/bin/zsh').existsSync()) '/bin/zsh'];
    final root = Directory(
      (await Directory.systemTemp.createTemp('acp-grok-cursor-coexist-'))
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => root.delete(recursive: true));
    final grokBin = Directory('${root.path}/.grok/bin')
      ..createSync(recursive: true);
    final localBin = Directory('${root.path}/.local/bin')
      ..createSync(recursive: true);
    final agentHost = File('${grokBin.path}/agent-host')
      ..writeAsStringSync('#!/bin/sh\nexit 0\n');
    await Process.run('chmod', ['+x', agentHost.path]);
    Link('${grokBin.path}/grok').createSync(agentHost.path);
    Link('${grokBin.path}/cursor-agent').createSync(agentHost.path);
    Link('${grokBin.path}/agent').createSync(agentHost.path);

    final realCursor = File('${localBin.path}/cursor-agent')
      ..writeAsStringSync('#!/bin/sh\nexit 0\n');
    final realAgent = File('${localBin.path}/agent')
      ..writeAsStringSync('#!/bin/sh\nexit 0\n');
    await Process.run('chmod', ['+x', realCursor.path, realAgent.path]);

    const requested = {'grok', 'cursor-agent', 'agent'};
    final command = buildMonkeyMuxAcpExecutableProbeCommand(requested);
    for (final shell in shells) {
      final result = await Process.run(
        shell,
        ['-c', command],
        environment: {
          'HOME': root.path,
          'SHELL': shell,
          'PATH': '${grokBin.path}:${localBin.path}:/usr/bin:/bin',
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
      final parsed = parseMonkeyMuxAcpExecutableProbeResult(
        result.stdout as String,
        requested,
      );
      expect(parsed.paths, {
        'grok': '${grokBin.path}/grok',
        'cursor-agent': '${localBin.path}/cursor-agent',
        'agent': '${localBin.path}/agent',
      }, reason: shell);
      // Shadowed Cursor aliases are flagged as overrides so terminal auth
      // recovery preserves their absolute path instead of invoking Grok.
      expect(parsed.overrides, {'cursor-agent', 'agent'}, reason: shell);
    }

    // Without Grok aliases ahead of Cursor, Cursor stays a normal PATH hit.
    Link('${grokBin.path}/cursor-agent').deleteSync();
    Link('${grokBin.path}/agent').deleteSync();
    final unshadowed = await Process.run(
      '/bin/bash',
      ['-c', command],
      environment: {
        'HOME': root.path,
        'SHELL': '/bin/bash',
        'PATH': '${grokBin.path}:${localBin.path}:/usr/bin:/bin',
      },
      includeParentEnvironment: false,
    );
    expect(unshadowed.exitCode, 0, reason: '${unshadowed.stderr}');
    final unshadowedParsed = parseMonkeyMuxAcpExecutableProbeResult(
      unshadowed.stdout as String,
      requested,
    );
    expect(
      unshadowedParsed.paths['cursor-agent'],
      '${localBin.path}/cursor-agent',
    );
    expect(unshadowedParsed.overrides, isEmpty);
  });

  group('ACP support check', () {
    final check = acpHermesProvider.supportCheck!;
    final shells = ['/bin/bash', if (File('/bin/zsh').existsSync()) '/bin/zsh'];

    late Directory home;
    setUp(() async {
      // Resolved, so paths match what an interpreter reports on macOS.
      home = Directory(
        (await Directory.systemTemp.createTemp('acp-support-home'))
            .resolveSymbolicLinksSync(),
      );
    });
    tearDown(() => home.delete(recursive: true));

    // sshd runs the command with the login shell, as for the adapter probe.
    Future<ProcessResult> runIn(String shell, String command) => Process.run(
      shell,
      ['-c', command],
      environment: {
        'HOME': home.path,
        'SHELL': shell,
        'PATH': '${home.path}/fakebin:/usr/bin:/bin',
      },
      includeParentEnvironment: false,
    );

    Future<String> script(String path, String body) async {
      final file = File('${home.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString(body);
      await Process.run('chmod', ['+x', file.path]);
      return file.path;
    }

    // A fake Hermes: `acp --check` passes once something installed the
    // extra, and Hermes's own installer exists only when [selfInstall].
    Future<String> fakeHermes(String path, {bool selfInstall = false}) =>
        script(path, '''
#!/bin/sh
echo "\$*" >> "\$HOME/calls"
case "\$*" in
  "acp --check") [ -f "\$HOME/installed" ];;
  "pm install --extra acp --help") exit ${selfInstall ? 0 : 2};;
  "pm install --extra acp") touch "\$HOME/installed";;
  *) exit 2;;
esac
''');

    // A fake interpreter that records how the extra installer was called.
    const fakePython = r'''
#!/bin/sh
printf '%s|%s|%s\n' "$1" "$3" "$4" > "$HOME/python-args"
touch "$HOME/installed"
''';

    Future<AcpSupportStatus> runCheck(String executable) async {
      AcpSupportStatus? verdict;
      for (final shell in shells) {
        final result = await runIn(
          shell,
          buildAcpSupportCheckCommand(check, executable, isWindows: false),
        );
        expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
        final parsed = parseAcpSupportCheckOutput(result.stdout as String);
        expect(parsed, verdict ?? parsed, reason: shell);
        verdict = parsed;
      }
      return verdict!;
    }

    // Runs the repair from a missing state in every shell.
    Future<void> expectRepair(String executable) async {
      for (final shell in shells) {
        for (final name in ['installed', 'python-args', 'calls']) {
          final file = File('${home.path}/$name');
          if (file.existsSync()) file.deleteSync();
        }
        expect(await runCheck(executable), AcpSupportStatus.missing);
        final result = await runIn(
          shell,
          buildAcpSupportRepairCommand(check, executable, isWindows: false),
        );
        expect(
          result.exitCode,
          0,
          reason: '$shell: ${result.stdout}${result.stderr}',
        );
        expect(await runCheck(executable), AcpSupportStatus.supported);
      }
    }

    test('reads exit status 1 as missing and anything else as ready', () async {
      // Even when a startup file turns on errexit.
      await File('${home.path}/.bashrc').writeAsString('set -e\n');
      await File('${home.path}/.zshrc').writeAsString('set -e\n');
      final hermes = await fakeHermes('venv/bin/hermes');
      expect(await runCheck(hermes), AcpSupportStatus.missing);
      expect(File('${home.path}/calls').readAsLinesSync().first, 'acp --check');
      await File('${home.path}/installed').create();
      expect(await runCheck(hermes), AcpSupportStatus.supported);
      // A Hermes too old to know the check exits 2 and still launches.
      final old = await script('old/hermes', '#!/bin/sh\nexit 2\n');
      expect(await runCheck(old), AcpSupportStatus.supported);
    }, testOn: 'mac-os || linux');

    test('treats output without a verdict as unknown', () {
      expect(
        parseAcpSupportCheckOutput('profile chatter\n'),
        AcpSupportStatus.unknown,
      );
    });

    test('installs into the venv a chain of links resolves into', () async {
      await File('${home.path}/venv/pyvenv.cfg').create(recursive: true);
      await script('venv/bin/python', fakePython);
      await fakeHermes('venv/bin/hermes');
      final local = Link('${home.path}/.local/bin/hermes');
      await local.create('../../venv/bin/hermes', recursive: true);
      final entry = Link('${home.path}/bin/hermes');
      await entry.create(local.path, recursive: true);

      await expectRepair(entry.path);
      expect(
        File('${home.path}/python-args').readAsStringSync(),
        '-c|hermes-agent|acp\n',
      );
    }, testOn: 'mac-os || linux');

    test('uses the shebang interpreter outside a venv', () async {
      // `hermes` runs through the fake interpreter, which records -c calls.
      final python = await script('fakebin/python3', r'''
#!/bin/sh
if [ "$1" = -c ]; then
  printf '%s|%s|%s\n' "$1" "$3" "$4" > "$HOME/python-args"
  touch "$HOME/installed"; exit 0
fi
shift
case "$*" in
  "acp --check") [ -f "$HOME/installed" ];;
  *) exit 2;;
esac
''');
      // Through env: macOS cannot use a script as a shebang interpreter.
      final hermes = await script(
        'userbin/hermes',
        '#!/usr/bin/env $python\nraise SystemExit(1)\n',
      );
      await expectRepair(hermes);
      expect(
        File('${home.path}/python-args').readAsStringSync(),
        '-c|hermes-agent|acp\n',
      );
    }, testOn: 'mac-os || linux');

    test('falls back to the CLI installer for a wrapper launcher', () async {
      final hermes = await fakeHermes('bin/hermes', selfInstall: true);
      await expectRepair(hermes);
      expect(
        File('${home.path}/calls').readAsLinesSync(),
        contains('pm install --extra acp'),
      );
    }, testOn: 'mac-os || linux');

    test('fails when no Python environment can be found', () async {
      final hermes = await fakeHermes('other/hermes');
      final result = await runIn(
        shells.first,
        buildAcpSupportRepairCommand(check, hermes, isWindows: false),
      );
      expect(result.exitCode, isNot(0));
      expect(
        result.stdout,
        contains('Cannot find the Python environment that runs'),
      );
    }, testOn: 'mac-os || linux');

    test('installs the extra requirements with a real interpreter', () async {
      final python = (await Process.run('/bin/sh', [
        '-c',
        'command -v python3',
      ])).stdout.toString().trim();
      if (python.isEmpty) {
        markTestSkipped('python3 is not installed');
        return;
      }
      final venv = '${home.path}/venv';
      final created = await Process.run(python, [
        '-m',
        'venv',
        '--without-pip',
        venv,
      ]);
      if (created.exitCode != 0) {
        markTestSkipped('python3 cannot create a venv: ${created.stderr}');
        return;
      }
      final sitePackages = (await Process.run('$venv/bin/python', [
        '-c',
        'import sysconfig; print(sysconfig.get_path("purelib"))',
      ])).stdout.toString().trim();
      await File('$sitePackages/hermes_agent-1.0.dist-info/METADATA')
          .create(recursive: true);
      await File('$sitePackages/hermes_agent-1.0.dist-info/METADATA')
          .writeAsString(
            'Metadata-Version: 2.1\nName: hermes-agent\nVersion: 1.0\n'
            'Provides-Extra: acp\n'
            'Requires-Dist: httpx>=0.27\n'
            'Requires-Dist: agent-client-protocol==0.9.0; extra == "acp"\n'
            'Requires-Dist: anyio==4.0; python_version >= "3.11" and '
            'extra == "acp"\n'
            "Requires-Dist: anyio==3.0; extra == 'acp' and "
            "python_version < '3.11'\n"
            "Requires-Dist: mcp==1.0; extra == 'mcp'\n",
          );
      // Without pip in the venv the installer hands the requirements to uv.
      await script('fakebin/uv', r'''
#!/bin/sh
printf '%s\n' "$*" > "$HOME/uv-args"
touch "$HOME/installed"
''');
      final hermes = await fakeHermes('venv/bin/hermes');
      for (final shell in shells) {
        await File('${home.path}/installed').create();
        await File('${home.path}/installed').delete();
        final result = await runIn(
          shell,
          buildAcpSupportRepairCommand(check, hermes, isWindows: false),
        );
        expect(result.exitCode, 0, reason: '$shell: ${result.stderr}');
        expect(
          File('${home.path}/uv-args').readAsStringSync(),
          // Other markers stay for the installer to evaluate.
          'pip install --python $venv/bin/python agent-client-protocol==0.9.0 '
          'anyio==4.0; python_version >= "3.11" '
          "anyio==3.0; python_version < '3.11'\n",
        );
      }
    }, testOn: 'mac-os || linux');

    test('Windows runs the check and repair through the profile PATH', () {
      const exe = r'C:\Users\demo\.local\bin\hermes.exe';
      final checkScript = decodeEncodedPowerShell(
        buildAcpSupportCheckCommand(check, exe, isWindows: true),
      );
      expect(checkScript, contains(powerShellProfilePathPreamble));
      expect(
        checkScript,
        contains(
          r"& 'C:/Users/demo/.local/bin/hermes.exe' 'acp' '--check' *> $null;",
        ),
      );
      expect(checkScript, contains(r'if($LASTEXITCODE -eq 1)'));

      final repair = decodeEncodedPowerShell(
        buildAcpSupportRepairCommand(check, exe, isWindows: true),
      );
      expect(repair, contains(powerShellProfilePathPreamble));
      expect(repair, contains("'pyvenv.cfg'"));
      expect(
        repair,
        contains(r"& $__flExe 'pm' 'install' '--extra' 'acp' '--help'"),
      );
      final python = RegExp(
        r"& \$__flPy -c '(.*)' 'hermes-agent' 'acp';",
        dotAll: true,
      ).firstMatch(repair);
      expect(python, isNotNull);
      // Windows PowerShell 5.1 mangles double quotes in native arguments.
      expect(python![1], isNot(contains('"')));
      expect(
        repair,
        endsWith(r"& $__flExe 'acp' '--check';exit $LASTEXITCODE"),
      );
    });
  });

  test('only dependency paths can use a different executable basename', () {
    const output =
        'muse\u001f/tools/custom-muse\n'
        'npx\u001f/tools/unapproved-adapter\n';
    expect(
      parseMonkeyMuxAcpExecutableProbeOutput(output, const ['muse', 'npx']),
      isEmpty,
    );
    expect(
      parseMonkeyMuxAcpExecutableProbeOutput(
        output,
        const ['muse', 'npx'],
        dependencyNames: const {'muse'},
      ),
      {'muse': '/tools/custom-muse'},
    );
  });

  test('starts, lists, statuses, and stops bridges on POSIX', () async {
    final client = MockSshClient();
    final commands = <String>[];
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
      invocation,
    ) async {
      final command = invocation.positionalArguments.single as String;
      commands.add(command);
      final channel = _TestChannel();
      scheduleMicrotask(() async {
        if (command.contains("'start'")) {
          channel.addSplitText(
            _frame({'version': 1, 'type': 'started', 'bridgeId': _bridgeId}),
            [5, 17],
          );
        } else if (command.contains("'list'")) {
          channel.addText(
            _frame({
              'version': 1,
              'type': 'list',
              'bridges': [_metadata()],
            }),
          );
        } else if (command.contains("'status'")) {
          channel.addText(
            _frame({
              'version': 1,
              'type': 'status',
              'bridgeId': _bridgeId,
              'bridge': _metadata(),
            }),
          );
        } else if (command.contains("'stop'")) {
          channel.addText(
            _frame({'version': 1, 'type': 'stopping', 'bridgeId': _bridgeId}),
          );
        }
        await channel.remoteClose();
      });
      return channel.session;
    });
    final session = _sshSession(client);
    final installer = _FakeInstaller(
      const MonkeyMuxInstallation(
        executablePath: '/home/demo/.monkeyssh/monkeymux',
        platform: 'linux-amd64',
        version: 'test',
      ),
    );
    final service = MonkeyMuxAcpBridgeService(installer: installer);

    final started = await service.start(
      session: session,
      providerId: 'copilot',
      providerLabel: "Copilot's CLI",
      launchArgv: const ['copilot', '--acp'],
      cwd: '/home/demo/project with spaces',
    );
    Future<bool> confirmInstall(MonkeyMuxInstallRequest _) async => true;
    final bridges = await service.list(session, confirmInstall: confirmInstall);
    expect(installer.lastConfirmInstall, same(confirmInstall));
    expect(installer.lastPriority, SshExecPriority.normal);
    final status = await service.status(session, _bridgeId);
    await service.stop(session, _bridgeId);

    expect(started.bridgeId, _bridgeId);
    expect(bridges.single.id, _bridgeId);
    expect(bridges.single.providerId, 'builtin:copilot-cli');
    expect(bridges.single.sessionId, 'session-1');
    expect(bridges.single.cwd, '/home/demo/project with spaces');
    expect(
      bridges.single.pendingPermissionCount,
      isNull,
      reason: 'This helper does not report request kinds.',
    );
    expect(bridges.single.pendingInputCount, isNull);
    expect(status.state, MonkeyMuxAcpProviderState.running);
    expect(commands, hasLength(4));
    // The label and command travel encoded, so no login shell parses them.
    final startArgv = decodeMonkeyMuxLoginShellSafeCommand(commands.first);
    expect(startArgv[startArgv.indexOf('--provider') + 1], "Copilot's CLI");
    expect(commands.first, isNot(contains("Copilot's")));
    expect(commands.first, contains("'/home/demo/project with spaces'"));
  });

  test('parses optional sessionTitle from bridge metadata', () async {
    final emojiTitle = List.filled(130, '😀').join();
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          final channel = _TestChannel();
          scheduleMicrotask(() async {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'list',
                'bridges': [
                  {
                    ..._metadata(),
                    'openSessionIds': ['parent', '', 'x' * 257, 12],
                    'recoveryPending': true,
                    'providerId': 'any-agent',
                    'provider': 'Any agent',
                    'sessionTitle': 'Fix UI Alignment And Reconnect State',
                  },
                  {
                    ..._metadata(id: 'abcdef0123456789abcdef0123456789'),
                    'providerId': 'builtin:claude-agent-acp',
                    'provider': 'Claude Agent',
                    'sessionTitle': '   ',
                  },
                  {
                    ..._metadata(id: '11111111111111111111111111111111'),
                    'sessionTitle': emojiTitle,
                  },
                ],
              }),
            );
            await channel.remoteClose();
          });
          return channel.session;
        });
    final bridges = await _bridgeService().list(_sshSession(client));
    expect(bridges, hasLength(3));
    expect(bridges[0].sessionTitle, 'Fix UI Alignment And Reconnect State');
    expect(bridges[0].openSessionIds, {'parent'});
    expect(bridges[0].recoveryPending, isTrue);
    expect(bridges[0].reportsSession('parent'), isTrue);
    expect(bridges[0].reportsSession('session-1'), isTrue);
    expect(bridges[0].reportsSession('unrelated'), isFalse);
    expect(bridges[1].sessionTitle, isNull);
    // A bridge started by an earlier app version keeps its old label.
    expect(bridges[1].provider, 'Claude Code');
    expect(bridges[2].sessionTitle, emojiTitle);
  });

  test('reads request kinds only from bridges that track them', () async {
    final client = MockSshClient();
    Map<String, Object?> bridge(String id, Map<String, Object?> extra) => {
      ..._metadata(id: id),
      ...extra,
    };
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          final channel = _TestChannel();
          scheduleMicrotask(() async {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'list',
                'bridges': [
                  bridge('a' * 32, {
                    'pendingPermissionCount': 1,
                    'permissionSessionRef': 'f' * 64,
                    'inputSessionRef': 'invalid',
                  }),
                  bridge('b' * 32, {'permissionRequestCount': 3}),
                  bridge('c' * 32, const {}),
                  bridge('d' * 32, {
                    'permissionRequestCount': 1,
                    'pendingAttentionCount': 1,
                  }),
                ],
              }),
            );
            await channel.remoteClose();
          });
          return channel.session;
        });
    final bridges = await _bridgeService().list(_sshSession(client));

    expect(bridges.first.permissionSessionRef, 'f' * 64);
    expect(bridges.first.inputSessionRef, isNull);
    expect(
      [
        for (final bridge in bridges)
          (bridge.pendingPermissionCount, bridge.pendingInputCount),
      ],
      [
        (1, 0),
        (0, 0),
        // Started by a helper that predates request kinds.
        (null, null),
        // An earlier build reported only a combined count.
        (null, null),
      ],
    );
  });

  test('reads working subagents, none from a helper that omits them', () async {
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          final channel = _TestChannel();
          scheduleMicrotask(() async {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'list',
                'bridges': [
                  {..._metadata(id: 'a' * 32), 'activeSubagentCount': 2},
                  _metadata(id: 'b' * 32),
                  {..._metadata(id: 'c' * 32), 'activeSubagentCount': -1},
                ],
              }),
            );
            await channel.remoteClose();
          });
          return channel.session;
        });
    final bridges = await _bridgeService().list(_sshSession(client));

    expect(
      [for (final bridge in bridges) bridge.activeSubagentCount],
      [2, 0, 0],
    );
  });

  test(
    'refuses custom agent arguments Windows would not pass exactly',
    () async {
      final client = MockSshClient();
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: r'C:\Users\demo\.monkeyssh\monkeymux.exe',
            platform: 'windows-amd64',
            version: 'test',
          ),
        ),
      );
      for (final argument in ['', '--config={"a":1}', 'a&calc']) {
        await expectLater(
          service.start(
            session: _sshSession(client, windows: true),
            providerId: 'goose',
            providerLabel: 'Goose',
            launchArgv: ['goose', 'acp', argument],
            cwd: r'C:\Users\demo',
          ),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (error) => error.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.invalidLaunch,
            ),
          ),
        );
      }
      await expectLater(
        service.start(
          session: _sshSession(client, windows: true),
          providerId: 'goose',
          providerLabel: 'Goose "dev"',
          launchArgv: const ['goose', 'acp'],
          cwd: r'C:\Users\demo',
        ),
        throwsA(isA<MonkeyMuxAcpBridgeException>()),
      );
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
    },
  );

  test('a custom agent must keep the encoded Windows command form', () {
    expect(
      acpWindowsCustomLaunchProblem(
        label: 'Goose',
        argv: const ['goose', 'acp'],
        providerId: 'goose',
      ),
      isNull,
    );
    // Long enough to switch to `-Command "..."`, whose quotes PowerShell 5.1
    // would split on the way to the helper.
    final long = ['goose', 'acp', 'x' * 1700];
    expect(
      buildMonkeyMuxAcpProviderCommand(long, isWindows: true),
      contains('"'),
    );
    expect(
      acpWindowsCustomLaunchProblem(
        label: 'Goose',
        argv: long,
        providerId: 'goose',
      ),
      contains('too long'),
    );
    expect(
      acpWindowsCustomLaunchProblem(
        label: r'Goose dev\',
        argv: const ['goose'],
      ),
      isNotNull,
    );
    expect(
      acpWindowsCustomLaunchProblem(
        label: 'Goose',
        argv: const ['goose', r'C:\My Dir\'],
      ),
      isNotNull,
    );
  });

  test(
    'uses encoded PowerShell for Windows helper lifecycle commands',
    () async {
      final client = MockSshClient();
      final commands = <String>[];
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final command = invocation.positionalArguments.single as String;
        commands.add(command);
        final script = decodeEncodedPowerShell(command);
        final channel = _TestChannel();
        scheduleMicrotask(() async {
          if (script.contains("'start'")) {
            channel.addText(
              _frame({'version': 1, 'type': 'started', 'bridgeId': _bridgeId}),
            );
          } else if (script.contains("'list'")) {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'list',
                'bridges': [_metadata()],
              }),
            );
          } else if (script.contains("'status'")) {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'status',
                'bridgeId': _bridgeId,
                'bridge': _metadata(),
              }),
            );
          } else if (script.contains("'stop'")) {
            channel.addText(
              _frame({'version': 1, 'type': 'stopping', 'bridgeId': _bridgeId}),
            );
          }
          await channel.remoteClose();
        });
        return channel.session;
      });
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: r'C:\Users\demo\.monkeyssh\monkeymux.exe',
            platform: 'windows-amd64',
            version: 'test',
          ),
        ),
      );
      final session = _sshSession(client, windows: true);

      final started = await service.start(
        session: session,
        providerId: 'copilot',
        providerLabel: "Copilot's CLI",
        launchArgv: const [r'C:\Program Files\Copilot\copilot.exe', '--acp'],
        cwd: r'C:\Users\demo\project folder',
      );
      expect(started.bridgeId, _bridgeId);
      expect((await service.list(session)).single.id, _bridgeId);
      expect((await service.status(session, _bridgeId)).id, _bridgeId);
      await service.stop(session, _bridgeId);

      expect(commands, hasLength(4));
      final script = decodeEncodedPowerShell(commands.first);
      expect(
        script,
        contains(r"$__flAcpHelper='C:\Users\demo\.monkeyssh\monkeymux.exe'"),
      );
      expect(script, contains("'Copilot''s CLI'"));
      expect(script, contains(r"'C:\Users\demo\project folder'"));
      expect(
        decodeEncodedPowerShell(commands.last),
        contains("\$__flAcpArgs=@('acp','stop','$_bridgeId')"),
      );
    },
  );

  test('unwraps split output frames and sends ACKs', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] == 'hello') {
          channel.addSplitText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(nextSequence: 1),
            }),
            [2, 11, 37],
          );
          final output = _frame({
            'version': 1,
            'type': 'output',
            'bridgeId': _bridgeId,
            'sequence': 1,
            'data': {
              'jsonrpc': '2.0',
              'method': 'session/update',
              'params': {'text': 'café 🚀'},
            },
          });
          final bytes = utf8.encode(output);
          channel.stdout.add(
            Uint8List.fromList(bytes.sublist(0, bytes.length - 3)),
          );
          channel.stdout.add(
            Uint8List.fromList(bytes.sublist(bytes.length - 3)),
          );
        }
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final service = _bridgeService();
    final transport = service.connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);

    final incoming = await transport.incoming.first;

    expect(
      jsonDecode(utf8.decode(incoming).trim()),
      containsPair('method', 'session/update'),
    );
    await _waitUntil(
      () => channel.writes
          .map(_decodeFrame)
          .any((message) => message['type'] == 'ack'),
    );
    expect(channel.writes.map(_decodeFrame), contains(containsPair('ack', 1)));
  });

  test('carries the handoff messages of a bridge that hands off', () async {
    late _TestChannel channel;
    Map<String, Object?> output(String method, Map<String, Object?> params) => {
      'version': 1,
      'type': 'output',
      'bridgeId': _bridgeId,
      'data': {'jsonrpc': '2.0', 'method': method, 'params': params},
    };
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        channel
          ..addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'capabilities': ['writer_lease', kAcpAgentHandoffCapability],
              'bridge': {..._metadata(), 'permissionPolicy': 'autoAcceptEdits'},
            }),
          )
          // The bridge sends it outside the replay sequence.
          ..addText(
            _frame(
              output(kAcpHostPromptMethod, {
                'sessionId': 'session-1',
                'prompt': [
                  {'type': 'text', 'text': 'Codex finished task t1.'},
                ],
              }),
            ),
          );
      },
    );
    final sshClient = MockSshClient();
    when(() => sshClient.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(sshClient),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    expect(transport.supportsAgentHandoff, isFalse);
    final client = AcpClient(AcpJsonRpcConnection(transport: transport));
    addTearDown(client.close);
    final prompt = await client.hostPrompts.first;
    expect(transport.supportsAgentHandoff, isTrue);
    expect(prompt.sessionId, 'session-1');
    expect(prompt.text, 'Codex finished task t1.');
    await client.configureHandoff(
      const AcpHandoffConfig(enabled: true)
          .toJson(initialize: AcpClient.initializeParams()),
    );
    final inputs = channel.writes
        .map(_decodeFrame)
        .where((message) => message['type'] == 'input')
        .map((message) => message['data'])
        .toList();
    expect(inputs, [
      {
        'jsonrpc': '2.0',
        'method': kAcpHandoffConfigureMethod,
        'params': {
          'enabled': true,
          'autoApprove': false,
          'permissionPolicy': 'ask',
          'initialize': containsPair('protocolVersion', 1),
          'agents': isEmpty,
        },
      },
    ]);
    expect(
      transport.handshakeMetadata?.permissionPolicy,
      AcpPermissionPolicy.autoAcceptEdits,
    );
  });

  test('replacement transport resumes from the supplied bridge ACK', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        expect(message['lastAck'], 23);
        expect(message, isNot(contains('replayMode')));
        channel.addText(
          _frame({
            'version': 1,
            'type': 'hello',
            'bridgeId': _bridgeId,
            'clientId': _otherBridgeId,
            'canSend': true,
            'bridge': _metadata(nextSequence: 23),
          }),
        );
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      lastAcknowledgedSequence: 23,
    );
    addTearDown(transport.close);

    await _waitUntil(() => transport.isConnected);
    expect(transport.lastDeliveredSequence, 23);
    expect(transport.didSkipHistoricalReplay(), isFalse);
  });

  for (final overflow in [false, true]) {
    test(
      'replay barrier waits through a delayed handshake and status, overflow=$overflow',
      () async {
        final channel = _TestChannel();
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => channel.session);
        final transport = _bridgeService().connect(
          sessionProvider: () async => _sshSession(client),
          bridgeId: _bridgeId,
          providerId: 'pi',
          lastAcknowledgedSequence: 23,
          reconnectBackoff: const [],
        );
        addTearDown(transport.close);
        final received = <List<int>>[];
        final subscription = transport.incoming.listen(received.add);
        addTearDown(subscription.cancel);
        var finished = false;
        final replay = transport.waitForReplay().then((_) => finished = true);
        // Asked for along with the hello, the status costs no round trip.
        await _waitUntil(() => channel.writes.length == 2);
        expect(channel.writes.map((frame) => _decodeFrame(frame)['type']), [
          'hello',
          'status',
        ]);
        expect(finished, isFalse);
        channel.addText(
          _frame({
            'version': 1,
            'type': 'hello',
            'bridgeId': _bridgeId,
            'clientId': _otherBridgeId,
            'canSend': true,
            'bridge': _metadata(nextSequence: 25),
          }),
        );
        await _waitUntil(() => transport.isConnected);
        expect(finished, isFalse);
        if (overflow) {
          channel.addText(
            _frame({
              'version': 1,
              'type': 'overflow',
              'bridgeId': _bridgeId,
              'retainedFrom': 24,
            }),
          );
        }
        channel.addText(
          _historyOutput(24, {'jsonrpc': '2.0', 'method': 'old-message'}),
        );
        if (!overflow) {
          channel.addText(
            _historyOutput(25, {'jsonrpc': '2.0', 'method': 'turn-complete'}),
          );
        }
        await _waitUntil(() => received.length == (overflow ? 1 : 2));
        expect(finished, isFalse);
        channel.addText(
          _frame({
            'version': 1,
            'type': 'status',
            'bridge': _metadata(nextSequence: 25),
          }),
        );
        await replay;
        expect(finished, isTrue);
        await transport.waitForReplay();
        // The helper's name for the session "s".
        const sessionRef =
            '043a718774c572bd8a25adbeb1bfcd5c'
            '0256ae11cecf9f9c3f925d0e52beaf89';
        final status = transport.readStatus();
        final concurrentPoll = transport.readStatus();
        channel.addText(
          _frame({
            'version': 1,
            'type': 'status',
            'bridge': {
              ..._metadata(nextSequence: 26),
              'inFlightTurnCount': 1,
              'inFlightSessionRefs': [sessionRef],
            },
          }),
        );
        expect((await status).inFlightTurnCount, 1);
        expect((await status).hasTurnInFlightFor('s'), isTrue);
        expect((await status).hasTurnInFlightFor('another chat'), isFalse);
        expect((await concurrentPoll).nextSequence, 26);
        expect(
          channel.writes
              .map(_decodeFrame)
              .where((frame) => frame['type'] == 'status'),
          hasLength(2),
        );
      },
    );
  }

  test('closing transport fails a pending replay barrier', () async {
    final channel = _TestChannel();
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'pi',
      reconnectBackoff: const [],
    );
    final failure = expectLater(
      transport.waitForReplay(),
      throwsA(isA<Exception>()),
    );
    await transport.close();
    await failure;
  });

  test('replacement transport queues input before its initial handshake', () async {
    final helloSent = Completer<void>();
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] == 'hello' && !helloSent.isCompleted) {
          helloSent.complete();
        }
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      lastAcknowledgedSequence: 23,
    );
    addTearDown(transport.close);

    await helloSent.future;
    await transport.write(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'})}\n',
      ),
    );
    expect(
      channel.writes.map(_decodeFrame),
      isNot(contains(containsPair('type', 'input'))),
    );

    channel.addText(
      _frame({
        'version': 1,
        'type': 'hello',
        'bridgeId': _bridgeId,
        'clientId': _otherBridgeId,
        'canSend': true,
        'bridge': _metadata(nextSequence: 23),
      }),
    );
    await _waitUntil(
      () => channel.writes
          .map(_decodeFrame)
          .any((message) => message['type'] == 'input'),
    );
  });

  test('safe short direct replay holds client input until high-water', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        expect(message['lastAck'], 0);
        expect(message['replayMode'], 'adaptive');
        channel
          ..addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'replayMode': 'direct',
              'bridge': _metadata(nextSequence: 2, pendingRequestCount: 0),
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': 1,
              'data': {'jsonrpc': '2.0', 'method': 'short-history/1'},
            }),
          );
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);
    final incoming = StreamIterator(transport.incomingFrames);
    addTearDown(incoming.cancel);

    expect(await incoming.moveNext(), isTrue);
    expect(incoming.current.message['method'], 'short-history/1');
    expect(incoming.current.isReplay, isTrue);
    for (var id = 1; id <= 32; id++) {
      await transport.write(
        utf8.encode(
          '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': 'initialize'})}\n',
        ),
      );
    }
    await expectLater(
      transport.write(
        utf8.encode(
          '${jsonEncode({'jsonrpc': '2.0', 'id': 33, 'method': 'initialize'})}\n',
        ),
      ),
      throwsA(
        isA<MonkeyMuxAcpBridgeException>().having(
          (error) => error.kind,
          'kind',
          MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
        ),
      ),
    );
    expect(
      channel.writes.map(_decodeFrame),
      isNot(contains(containsPair('type', 'input'))),
    );

    channel.addText(
      _frame({
        'version': 1,
        'type': 'output',
        'bridgeId': _bridgeId,
        'sequence': 2,
        'data': {'jsonrpc': '2.0', 'method': 'short-history/2'},
      }),
    );
    expect(await incoming.moveNext(), isTrue);
    await _waitUntil(
      () =>
          channel.writes
              .map(_decodeFrame)
              .where((message) => message['type'] == 'input')
              .length ==
          32,
    );

    expect(transport.lastDeliveredSequence, 2);
    expect(transport.didSkipHistoricalReplay(), isFalse);
    expect(incoming.current.isReplay, isTrue);
    channel.addText(_historyOutput(3, {'jsonrpc': '2.0', 'method': 'live'}));
    expect(await incoming.moveNext(), isTrue);
    expect(incoming.current.isReplay, isFalse);
  });

  for (final overflow in [false, true]) {
    test('direct replay reconnect handles incremental overflow=$overflow', () async {
      final channels = <_TestChannel>[];
      var opens = 0;
      final releaseSecondReplay = Completer<void>();
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        _,
      ) async {
        opens += 1;
        late _TestChannel channel;
        channel = _TestChannel(
          onWrite: (value) {
            final message = jsonDecode(value) as Map<String, dynamic>;
            if (message['type'] != 'hello') return;
            if (opens == 1) {
              expect(message['lastAck'], 0);
              expect(message['replayMode'], 'adaptive');
              channel.addText(
                '${_frame({'version': 1, 'type': 'hello', 'bridgeId': _bridgeId, 'clientId': _otherBridgeId, 'canSend': true, 'replayMode': 'direct', 'bridge': _metadata(nextSequence: 2)})}${_frame({
                  'version': 1,
                  'type': 'output',
                  'bridgeId': _bridgeId,
                  'sequence': 1,
                  'data': {'jsonrpc': '2.0', 'method': 'direct/1'},
                })}',
              );
              return;
            }
            expect(message['lastAck'], 1);
            expect(message, isNot(contains('replayMode')));
            channel.addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'bridge': _metadata(nextSequence: overflow ? 3 : 2),
              }),
            );
            if (overflow) {
              channel.addText(
                _frame({
                  'version': 1,
                  'type': 'overflow',
                  'bridgeId': _bridgeId,
                  'retainedFrom': 3,
                }),
              );
            }
            unawaited(
              releaseSecondReplay.future.then(
                (_) => channel.addText(
                  _frame({
                    'version': 1,
                    'type': 'output',
                    'bridgeId': _bridgeId,
                    'sequence': overflow ? 3 : 2,
                    'data': {'jsonrpc': '2.0', 'method': 'direct/2'},
                  }),
                ),
              ),
            );
          },
        );
        channels.add(channel);
        return channel.session;
      });
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(milliseconds: 100)],
      );
      addTearDown(transport.close);
      final errors = <MonkeyMuxAcpBridgeException>[];
      final errorsSub = transport.errors.listen(errors.add);
      addTearDown(errorsSub.cancel);
      final incoming = StreamIterator<List<int>>(transport.incoming);
      addTearDown(incoming.cancel);

      expect(await incoming.moveNext(), isTrue);
      // Disconnect only after the first frame is delivered. The wire pump
      // can yield under load; closing from onWrite can discard that frame
      // before delivery, so the reconnect would not start from ACK 1.
      await channels.single.remoteClose();
      await _waitUntil(() => !transport.isConnected);
      // Input written during the backoff queues instead of failing the
      // connection, then flushes on the reattached channel.
      await transport.write(
        utf8.encode(
          '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'})}\n',
        ),
      );
      expect(
        channels.single.writes.map(_decodeFrame),
        isNot(contains(containsPair('type', 'input'))),
      );
      await _waitUntil(() => channels.length == 2);

      releaseSecondReplay.complete();
      expect(await incoming.moveNext(), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(
        channels[1].writes.map(_decodeFrame),
        contains(containsPair('data', containsPair('method', 'initialize'))),
      );
      expect(transport.lastDeliveredSequence, overflow ? 3 : 2);
      expect(errors.map((error) => error.kind), [
        if (overflow) MonkeyMuxAcpBridgeErrorKind.replayOverflow,
      ]);
    });
  }

  test('legacy bridge with no pending requests skips queued replay', () async {
    final channels = <_TestChannel>[];
    var opens = 0;
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
      _,
    ) async {
      opens += 1;
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          final message = jsonDecode(value) as Map<String, dynamic>;
          if (message['type'] != 'hello') return;
          if (opens == 1) {
            expect(message['lastAck'], 0);
            expect(message['replayMode'], 'adaptive');
            channel.addText(
              '${_frame({'version': 1, 'type': 'hello', 'bridgeId': _bridgeId, 'clientId': _otherBridgeId, 'canSend': true, 'bridge': _metadata(nextSequence: 40000, pendingRequestCount: 0)})}${_frame({
                'version': 1,
                'type': 'output',
                'bridgeId': _bridgeId,
                'sequence': 1,
                'data': {'jsonrpc': '2.0', 'method': 'stale-history'},
              })}',
            );
            return;
          }
          expect(message['lastAck'], 40000);
          expect(message, isNot(contains('replayMode')));
          channel
            ..addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'bridge': _metadata(
                  nextSequence: 40000,
                  pendingRequestCount: 0,
                ),
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'output',
                'bridgeId': _bridgeId,
                'sequence': 40001,
                'data': {'jsonrpc': '2.0', 'method': 'live'},
              }),
            );
        },
      );
      channels.add(channel);
      return channel.session;
    });
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      reconnectBackoff: const [],
    );
    final statuses = <MonkeyMuxAcpTransportStatus>[];
    final stateSub = transport.states.listen((s) => statuses.add(s.status));
    addTearDown(() async {
      await stateSub.cancel();
      await transport.close();
    });

    final incoming = jsonDecode(
      utf8.decode(await transport.incoming.first),
    ) as Map<String, dynamic>;

    expect(channels, hasLength(2));
    expect(incoming['method'], 'live');
    expect(transport.lastDeliveredSequence, 40001);
    expect(transport.didSkipHistoricalReplay(), isTrue);
    expect(statuses, isNot(contains(MonkeyMuxAcpTransportStatus.reconnecting)));
  });

  test(
    'fresh attach baselines history but preserves pending requests',
    () async {
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          final message = jsonDecode(value) as Map<String, dynamic>;
          if (message['type'] != 'hello') return;
          expect(message['lastAck'], 0);
          expect(message['replayMode'], 'adaptive');
          channel
            ..addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'replayMode': 'pending',
                'bridge': _metadata(nextSequence: 40000),
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'pending',
                'bridgeId': _bridgeId,
                'data': {
                  'jsonrpc': '2.0',
                  'method': 'session/update',
                  'params': {
                    'sessionId': 's',
                    'update': {
                      'sessionUpdate': 'tool_call',
                      'toolCallId': 'past',
                      'status': 'in_progress',
                    },
                  },
                },
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'pending',
                'bridgeId': _bridgeId,
                'data': {
                  'jsonrpc': '2.0',
                  'id': 'permission-1',
                  'method': 'session/request_permission',
                },
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'replay_end',
                'bridgeId': _bridgeId,
                'replayMode': 'pending',
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'output',
                'bridgeId': _bridgeId,
                'sequence': 40001,
                'data': {'jsonrpc': '2.0', 'method': 'live'},
              }),
            );
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);

      final incoming = await transport.incomingFrames.take(3).toList();
      expect(
        incoming.map((frame) => (frame.message['method'], frame.isReplay)),
        [
          ('session/update', true),
          ('session/request_permission', false),
          ('live', false),
        ],
      );
      expect(transport.lastDeliveredSequence, 40001);
      await _waitUntil(
        () => channel.writes
            .map(_decodeFrame)
            .any((message) => message['ack'] == 40001),
      );
      final acknowledgements = channel.writes
          .map(_decodeFrame)
          .where((message) => message['type'] == 'ack')
          .map((message) => message['ack']);
      expect(acknowledgements, containsAllInOrder([40000, 40001]));
    },
  );

  test(
    'retries pending replay when the channel drops before replay end',
    () async {
      final channels = <_TestChannel>[];
      var opens = 0;
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            opens += 1;
            late _TestChannel channel;
            channel = _TestChannel(
              onWrite: (value) {
                final message = jsonDecode(value) as Map<String, dynamic>;
                if (message['type'] != 'hello') return;
                expect(message['lastAck'], 0);
                expect(message['replayMode'], 'adaptive');
                channel
                  ..addText(
                    _frame({
                      'version': 1,
                      'type': 'hello',
                      'bridgeId': _bridgeId,
                      'clientId': _otherBridgeId,
                      'canSend': true,
                      'replayMode': 'pending',
                      'bridge': _metadata(nextSequence: 5),
                    }),
                  )
                  ..addText(
                    _frame({
                      'version': 1,
                      'type': 'pending',
                      'bridgeId': _bridgeId,
                      'data': {
                        'jsonrpc': '2.0',
                        'id': 'permission-retried',
                        'method': 'session/request_permission',
                      },
                    }),
                  );
                if (opens == 1) {
                  unawaited(channel.remoteClose());
                  return;
                }
                channel
                  ..addText(
                    _frame({
                      'version': 1,
                      'type': 'replay_end',
                      'bridgeId': _bridgeId,
                      'replayMode': 'pending',
                    }),
                  )
                  ..addText(
                    _frame({
                      'version': 1,
                      'type': 'output',
                      'bridgeId': _bridgeId,
                      'sequence': 6,
                      'data': {'jsonrpc': '2.0', 'method': 'live-after-retry'},
                    }),
                  );
              },
            );
            channels.add(channel);
            return channel.session;
          });
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration(milliseconds: 1)],
      );
      addTearDown(transport.close);

      final incoming = await transport.incoming
          .take(2)
          .map(
            (bytes) => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          )
          .toList();

      expect(channels, hasLength(2));
      expect(incoming.map((message) => message['method']), [
        'session/request_permission',
        'live-after-retry',
      ]);
      expect(transport.lastDeliveredSequence, 6);
      await _waitUntil(
        () => channels[1].writes
            .map(_decodeFrame)
            .any((message) => message['ack'] == 6),
      );
      expect(
        channels[1].writes.map(_decodeFrame),
        containsAll([containsPair('ack', 5), containsPair('ack', 6)]),
      );
    },
  );

  for (final writeFails in [false, true]) {
    test(
      'reconnects and resumes replay from the last ACK, writeFails=$writeFails',
      () async {
        final channels = <_TestChannel>[];
        var opens = 0;
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              opens += 1;
              late _TestChannel channel;
              channel = _TestChannel(
                onWrite: (value) {
                  final message = jsonDecode(value) as Map<String, dynamic>;
                  if (message['type'] == 'input' && opens == 1) {
                    throw StateError('channel closed');
                  }
                  if (message['type'] != 'hello') return;
                  channel
                    ..addText(
                      _frame({
                        'version': 1,
                        'type': 'hello',
                        'bridgeId': _bridgeId,
                        'clientId': _otherBridgeId,
                        'canSend': true,
                        'bridge': _metadata(nextSequence: opens),
                      }),
                    )
                    ..addText(
                      _frame({
                        'version': 1,
                        'type': 'output',
                        'bridgeId': _bridgeId,
                        'sequence': opens,
                        'data': {'jsonrpc': '2.0', 'method': 'event/$opens'},
                      }),
                    );
                },
              );
              channels.add(channel);
              return channel.session;
            });
        final session = _sshSession(client);
        final transport = _bridgeService().connect(
          sessionProvider: () async => session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
          reconnectBackoff: const [Duration(milliseconds: 1)],
        );
        addTearDown(transport.close);
        final incoming = <Map<String, dynamic>>[];
        final subscription = transport.incoming.listen((bytes) {
          incoming.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
        });
        addTearDown(subscription.cancel);

        await _waitUntil(() => incoming.length == 1);
        if (writeFails) {
          await transport.write(
            utf8.encode(
              '{"jsonrpc":"2.0","id":1,"method":"first"}\n'
              '{"jsonrpc":"2.0","id":2,"method":"second"}\n',
            ),
          );
        } else {
          await channels.first.remoteClose();
        }
        await _waitUntil(() => incoming.length == 2);

        if (writeFails) {
          final sent = channels[1].writes
              .where((bytes) => _decodeFrame(bytes)['type'] == 'input')
              .toList();
          expect(sent.first, channels[0].writes.last);
          expect(
            sent.map((bytes) => (_decodeFrame(bytes)['data']! as Map)['id']),
            [1, 2],
          );
        }
        final secondHello = channels[1].writes.map(_decodeFrame).first;
        expect(secondHello['lastAck'], 1);
        expect(incoming.map((message) => message['method']), [
          'event/1',
          'event/2',
        ]);
      },
    );
  }

  test('reports overflow and accepts the first post-snapshot event', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        channel
          ..addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(nextSequence: 5),
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'overflow',
              'bridgeId': _bridgeId,
              'retainedFrom': 3,
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': 3,
              'data': {'jsonrpc': '2.0', 'method': 'retained'},
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': 6,
              'data': {'jsonrpc': '2.0', 'method': 'live'},
            }),
          );
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);
    final errorFuture = transport.errors.first;

    final bytes = await transport.incoming.take(2).toList();

    expect(
      (await errorFuture).kind,
      MonkeyMuxAcpBridgeErrorKind.replayOverflow,
    );
    expect(
      bytes.map(
        (frame) =>
            (jsonDecode(utf8.decode(frame)) as Map<String, dynamic>)['method'],
      ),
      ['retained', 'live'],
    );
    expect(transport.lastDeliveredSequence, 6);
  });

  test(
    'malformed live status metadata fails the transport terminally',
    () async {
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          final message = jsonDecode(value) as Map<String, dynamic>;
          if (message['type'] != 'hello') return;
          channel
            ..addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'bridge': _metadata(),
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'status',
                'bridgeId': _bridgeId,
                'bridge': 'invalid',
              }),
            );
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);

      expect(
        (await transport.errors.first).kind,
        MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
      );
      await expectLater(transport.incoming, emitsDone);
    },
  );

  test(
    'a burst of output pauses the channel until the pump catches up',
    () async {
      final (:transport, :channel) = await _openHistoryTransport(
        _DecodeDiagnostics(),
      );
      var received = 0;
      final frames = transport.incomingFrames.listen((_) => received += 1);
      addTearDown(frames.cancel);
      const count = 2048;
      final burst = StringBuffer();
      for (var sequence = 1; sequence <= count; sequence++) {
        burst.write(
          _historyOutput(sequence, {
            'jsonrpc': '2.0',
            'method': 'tail',
            'params': {'pad': 'p' * 960},
          }),
        );
      }
      channel.addText(burst.toString());
      await _waitUntil(() => channel.stdout.isPaused);

      await _waitUntil(
        () => received == count,
        timeout: const Duration(seconds: 10),
      );
      expect(channel.stdout.isPaused, isFalse);
    },
  );

  test('15 MB history decodes off-isolate and reaches RPC in order', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final rpc = AcpJsonRpcConnection(
      transport: transport,
      requestIdFactory: () => 'load',
    );
    addTearDown(rpc.close);
    final client = AcpClient(rpc);
    addTearDown(client.close);
    final timeline = AcpTimelineBuilder();
    final applied = client.updates.listen((update) {
      timeline.apply(update.update);
    });
    addTearDown(applied.cancel);
    final text = 'x' * (15 * 1024 * 1024);
    final history = utf8.encode(
      _historyOutput(1, {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': 'history-session',
              'update': {
                'sessionUpdate': 'tool_call',
                'toolCallId': 'tool-1',
                'rawOutput': text,
              },
            },
          }) +
          _historyOutput(2, {'jsonrpc': '2.0', 'method': 'tail'}) +
          _historyOutput(3, {
            'jsonrpc': '2.0',
            'id': 'load',
            'result': {'ok': true},
          }),
    );
    var yieldedDuringDecode = false;
    diagnostics.onStarted = () {
      Timer.run(() {
        yieldedDuringDecode = !diagnostics.completed.isCompleted;
      });
    };
    final notifications = <AcpJsonRpcNotification>[];
    final subscription = rpc.notifications.listen(notifications.add);
    addTearDown(subscription.cancel);
    final loaded = rpc.request('session/load');
    channel.stdout.add(history);
    expect(await loaded, {'ok': true});
    expect(diagnostics.offloaded, isTrue);
    expect(yieldedDuringDecode, isTrue);
    expect(notifications.map((n) => n.method), ['session/update', 'tail']);
    final update = (notifications.first.params! as Map)['update'] as Map;
    expect(update['rawOutput'], text);
    expect(() => update['rawOutput'] = 'changed', throwsUnsupportedError);
    final snapshot = timeline.snapshot();
    expect(snapshot.entries, hasLength(1));
    expect(snapshot.overflowed, isTrue);
    final toolEntry = snapshot.entries.single as AcpToolCallEntry;
    expect(toolEntry.rawOutput, isA<String>());
    expect(toolEntry.rawOutput! as String, startsWith('…'));
    expect((toolEntry.rawOutput! as String).length, lessThan(text.length));
    expect(
      approximateTimelineEntryBytes(toolEntry),
      lessThanOrEqualTo(const AcpTimelineLimits().maxEntryBytes),
    );
    expect(transport.lastDeliveredSequence, 3);
    final acks = channel.writes
        .map(_decodeFrame)
        .where((m) => m['type'] == 'ack')
        .map((m) => m['ack'])
        .toList();
    expect(acks, isNotEmpty);
    expect(acks.last, 3);
  });

  test(
    'late decoded subscriber receives already-acknowledged output',
    () async {
      final (:transport, :channel) = await _openHistoryTransport(
        _DecodeDiagnostics(),
      );
      channel.addText(
        _historyOutput(1, {
              'jsonrpc': '2.0',
              'method': 'history',
              'params': {'text': 'kept'},
            }) +
            _historyOutput(2, {
              'jsonrpc': '2.0',
              'id': 'permission-1',
              'method': 'permission',
            }),
      );
      await _waitUntil(() => transport.lastDeliveredSequence == 2);

      final rpc = AcpJsonRpcConnection(transport: transport);
      addTearDown(rpc.close);
      final notification = rpc.notifications.first;
      final permission = rpc.serverRequests.first;
      expect((await notification).params, {'text': 'kept'});
      expect((await permission).id, 'permission-1');
      // The alternative view cannot silently capture later output.
      expect(() => transport.incoming.listen((_) {}), throwsStateError);
    },
  );

  test('late byte subscriber receives buffered output in order', () async {
    final (:transport, :channel) = await _openHistoryTransport(
      _DecodeDiagnostics(),
    );
    channel.addText(
      _historyOutput(1, {'jsonrpc': '2.0', 'method': 'first'}) +
          _historyOutput(2, {'jsonrpc': '2.0', 'method': 'second'}),
    );
    await _waitUntil(() => transport.lastDeliveredSequence == 2);
    final frames = await transport.incoming.take(2).map(_decodeFrame).toList();
    expect(frames.map((frame) => frame['method']), ['first', 'second']);
    expect(() => transport.incomingFrames.listen((_) {}), throwsStateError);
  });

  test('worker pauses stdout and resumes queued frames in order', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final received = transport.incomingFrames.take(3).toList();
    var pausedDuringDecode = false;
    var resumeCount = 0;
    channel.stdout.onResume = () => resumeCount += 1;
    diagnostics.onStarted = () {
      pausedDuringDecode = channel.stdout.isPaused;
      channel.addText(
        _historyOutput(2, {'jsonrpc': '2.0', 'method': 'second'}) +
            _historyOutput(3, {'jsonrpc': '2.0', 'method': 'third'}),
      );
    };
    channel.addText(
      _historyOutput(1, {
        'jsonrpc': '2.0',
        'method': 'first',
        'params': {'text': 'x' * (4 * 1024 * 1024)},
      }),
    );
    final frames = await received;
    expect(pausedDuringDecode, isTrue);
    // Once when the pump has scanned most of the 4 MiB burst, once after the
    // worker decoded the frame.
    expect(resumeCount, 2);
    expect(channel.stdout.isPaused, isFalse);
    expect(frames.map((frame) => frame.message['method']), [
      'first',
      'second',
      'third',
    ]);
    expect(transport.lastDeliveredSequence, 3);
  });

  test('EOF during paused decoding drains the complete frame first', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final frame = transport.incomingFrames.first;
    final failed = transport.errors.first;
    diagnostics.onStarted = () => unawaited(channel.remoteClose());
    channel.addText(
      _historyOutput(1, {
        'jsonrpc': '2.0',
        'method': 'last',
        'params': {'text': 'x' * (4 * 1024 * 1024)},
      }),
    );
    expect((await frame).message['method'], 'last');
    expect((await failed).kind, MonkeyMuxAcpBridgeErrorKind.sshChannel);
    expect(transport.lastDeliveredSequence, 1);
  });

  test('close stays responsive while a large frame is decoding', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final frames = <Object>[];
    final subscription = transport.incomingFrames.listen(frames.add);
    addTearDown(subscription.cancel);
    final closed = Completer<void>();
    diagnostics.onStarted = () {
      Timer.run(() async {
        await transport.close();
        closed.complete();
      });
    };
    channel.addText(
      _historyOutput(1, {
        'jsonrpc': '2.0',
        'method': 'history',
        'params': {'text': 'x' * (4 * 1024 * 1024)},
      }),
    );
    await closed.future;
    await diagnostics.completed.future;
    await Future<void>.delayed(Duration.zero);
    expect(frames, isEmpty);
    expect(transport.lastDeliveredSequence, 0);
    expect(
      channel.writes.map(_decodeFrame).where((m) => m['type'] == 'ack'),
      isEmpty,
    );
  });

  test(
    'channel loss discards a large decode without acknowledging it',
    () async {
      final diagnostics = _DecodeDiagnostics();
      final (:transport, :channel) = await _openHistoryTransport(diagnostics);
      final frames = <Object>[];
      final subscription = transport.incomingFrames.listen(frames.add);
      addTearDown(subscription.cancel);
      diagnostics.onStarted = () {
        Timer.run(() async {
          // A write failure observes channel loss independently of paused
          // stdout. EOF is intentionally held until buffered input drains.
          when(() => channel.session.write(any()))
              .thenThrow(StateError('channel closed'));
          await transport.write(
            utf8.encode('{"jsonrpc":"2.0","method":"ping"}\n'),
          );
        });
      };
      final failed = transport.errors.first;
      channel.addText(
        _historyOutput(1, {
          'jsonrpc': '2.0',
          'method': 'history',
          'params': {'text': 'x' * (4 * 1024 * 1024)},
        }),
      );
      expect((await failed).kind, MonkeyMuxAcpBridgeErrorKind.sshChannel);
      await diagnostics.completed.future;
      await Future<void>.delayed(Duration.zero);
      expect(frames, isEmpty);
      expect(transport.lastDeliveredSequence, 0);
    },
  );

  test('malformed large frames fail with sanitized worker errors', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final failed = transport.errors.first;
    channel.addText('{"secret":"${'private' * 20000}"\n');
    final error = await failed;
    expect(error.kind, MonkeyMuxAcpBridgeErrorKind.invalidFrame);
    expect(error.toString(), isNot(contains('private')));
    expect(transport.lastDeliveredSequence, 0);
  });

  test('large replay yields while preserving every ordered frame', () async {
    const outputCount = 600;
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        final replay = StringBuffer()
          ..write(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(nextSequence: outputCount),
            }),
          )
          ..write(
            _frame({
              'version': 1,
              'type': 'overflow',
              'bridgeId': _bridgeId,
              'retainedFrom': 1,
            }),
          );
        for (var sequence = 1; sequence <= outputCount; sequence++) {
          replay.write(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': sequence,
              'data': {'jsonrpc': '2.0', 'method': 'event/$sequence'},
            }),
          );
        }
        channel.addText(replay.toString());
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);

    final methods = <String>[];
    var eventLoopYielded = false;
    final replayComplete = Completer<void>();
    final subscription = transport.incoming.listen((bytes) {
      final message = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      methods.add(message['method']! as String);
      if (methods.length == 1) {
        Timer.run(() => eventLoopYielded = true);
      }
      if (methods.length == outputCount) replayComplete.complete();
    });
    addTearDown(subscription.cancel);

    await replayComplete.future;

    expect(eventLoopYielded, isTrue);
    expect(methods, hasLength(outputCount));
    expect(methods.first, 'event/1');
    expect(methods.last, 'event/$outputCount');
    expect(transport.lastDeliveredSequence, outputCount);
  });

  test('background ingest pauses between turns', () async {
    const outputCount = 600;
    // About 1.2 MiB, so at least ten 128 KiB turns and nine pauses.
    final padding = 'x' * 2000;
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        final replay = StringBuffer()
          ..write(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(nextSequence: outputCount),
            }),
          )
          ..write(
            _frame({
              'version': 1,
              'type': 'overflow',
              'bridgeId': _bridgeId,
              'retainedFrom': 1,
            }),
          );
        for (var sequence = 1; sequence <= outputCount; sequence++) {
          replay.write(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': sequence,
              'data': {
                'jsonrpc': '2.0',
                'method': 'event/$sequence',
                'params': {'padding': padding},
              },
            }),
          );
        }
        channel.addText(replay.toString());
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    )..backgroundIngest = true;
    addTearDown(transport.close);

    final arrivals = <Duration>[];
    final replayComplete = Completer<void>();
    final clock = Stopwatch()..start();
    final subscription = transport.incoming.listen((_) {
      arrivals.add(clock.elapsed);
      if (arrivals.length == outputCount) replayComplete.complete();
    });
    addTearDown(subscription.cancel);

    await replayComplete.future;

    // Each turn ends with a pause, and a timer never fires early.
    var pauses = 0;
    for (var index = 1; index < arrivals.length; index++) {
      if (arrivals[index] - arrivals[index - 1] >=
          const Duration(milliseconds: 8)) {
        pauses += 1;
      }
    }
    expect(pauses, greaterThanOrEqualTo(8));
    expect(transport.lastDeliveredSequence, outputCount);
  });

  test(
    'accepts interior replay gaps through the hello high-water mark',
    () async {
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          final message = jsonDecode(value) as Map<String, dynamic>;
          if (message['type'] != 'hello') return;
          channel
            ..addText(
              _frame({
                'version': 1,
                'type': 'hello',
                'bridgeId': _bridgeId,
                'clientId': _otherBridgeId,
                'canSend': true,
                'bridge': _metadata(nextSequence: 5),
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'overflow',
                'bridgeId': _bridgeId,
                'retainedFrom': 1,
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'output',
                'bridgeId': _bridgeId,
                'sequence': 1,
                'data': {
                  'jsonrpc': '2.0',
                  'id': 'permission-1',
                  'method': 'session/request_permission',
                },
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'state',
                'bridgeId': _bridgeId,
                'sequence': 4,
                'state': 'running',
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'output',
                'bridgeId': _bridgeId,
                'sequence': 5,
                'data': {'jsonrpc': '2.0', 'method': 'tail'},
              }),
            );
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);
      final errors = <MonkeyMuxAcpBridgeException>[];
      final errorSubscription = transport.errors.listen(errors.add);
      addTearDown(errorSubscription.cancel);

      final incoming = await transport.incoming
          .take(2)
          .map(
            (bytes) => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
          )
          .toList();
      await Future<void>.delayed(Duration.zero);

      expect(incoming.first['method'], 'session/request_permission');
      expect(incoming.last['method'], 'tail');
      expect(errors.map((error) => error.kind), [
        MonkeyMuxAcpBridgeErrorKind.replayOverflow,
      ]);
      expect(transport.lastDeliveredSequence, 5);
      expect(transport.isConnected, isTrue);
    },
  );

  test('rejects a live gap after the replay high-water mark', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] != 'hello') return;
        channel
          ..addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(nextSequence: 3),
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'overflow',
              'bridgeId': _bridgeId,
              'retainedFrom': 1,
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': 1,
              'data': {
                'jsonrpc': '2.0',
                'id': 'permission-1',
                'method': 'session/request_permission',
              },
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'state',
              'bridgeId': _bridgeId,
              'sequence': 3,
              'state': 'running',
            }),
          )
          ..addText(
            _frame({
              'version': 1,
              'type': 'output',
              'bridgeId': _bridgeId,
              'sequence': 5,
              'data': {'jsonrpc': '2.0', 'method': 'live-gap'},
            }),
          );
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);

    final errors = await transport.errors.take(2).toList();

    expect(errors.map((error) => error.kind), [
      MonkeyMuxAcpBridgeErrorKind.replayOverflow,
      MonkeyMuxAcpBridgeErrorKind.sequenceGap,
    ]);
    expect(transport.lastDeliveredSequence, 3);
    expect(transport.isConnected, isFalse);
  });

  for (final mode in ['resume', 'direct', 'pending', 'legacy']) {
    test(
      'draining exit consumes the final replay before closing: $mode',
      () async {
        final channel = _TestChannel();
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => channel.session);
        final transport = _bridgeService().connect(
          sessionProvider: () async => _sshSession(client),
          bridgeId: _bridgeId,
          providerId: 'copilot',
          lastAcknowledgedSequence: mode == 'resume' ? 1 : 0,
          reconnectBackoff: const [],
        );
        addTearDown(transport.close);
        final received = <List<int>>[];
        final subscription = transport.incoming.listen(received.add);
        addTearDown(subscription.cancel);
        final error = transport.errors.first;
        await _waitUntil(() => channel.writes.isNotEmpty);
        await transport.write(
          utf8.encode(_frame({'jsonrpc': '2.0', 'id': 7, 'method': 'prompt'})),
        );
        final last = mode == 'resume' ? 3 : 2;
        channel.addText(
          _frame({
            'version': 1,
            'type': 'hello',
            'bridgeId': _bridgeId,
            'clientId': _otherBridgeId,
            'canSend': true,
            if (mode != 'resume')
              'replayMode': mode == 'legacy' ? 'direct' : mode,
            'bridge': {
              ..._metadata(
                state: 'exited',
                nextSequence: last,
                pendingRequestCount: 0,
              ),
              if (mode != 'legacy') 'drainingExit': true,
            },
          }),
        );
        if (mode == 'pending') {
          channel.addText(
            _frame({
              'version': 1,
              'type': 'replay_end',
              'bridgeId': _bridgeId,
              'replayMode': 'pending',
            }),
          );
        } else if (mode != 'legacy') {
          channel
            ..addText(
              _historyOutput(last - 1, {
                'jsonrpc': '2.0',
                'method': 'last-message',
              }),
            )
            ..addText(
              _frame({
                'version': 1,
                'type': 'state',
                'bridgeId': _bridgeId,
                'sequence': last,
                'state': 'exited',
                'exitCode': 17,
              }),
            );
        }
        expect((await error).kind, MonkeyMuxAcpBridgeErrorKind.providerExited);
        await Future<void>.delayed(Duration.zero);
        final sent = channel.writes.map(_decodeFrame);
        expect(sent.where((m) => m['type'] == 'input'), isEmpty);
        if (mode == 'legacy') {
          expect(received, isEmpty);
          return;
        }
        expect(
          sent.where((m) => m['type'] == 'ack').map((m) => m['ack']),
          contains(last),
        );
        if (mode != 'pending') {
          expect(_decodeFrame(received.single)['method'], 'last-message');
        }
      },
    );
  }

  test('rejects non-writer connections and provider exit', () async {
    Future<MonkeyMuxAcpBridgeException> run({
      required bool canSend,
      required bool exit,
    }) async {
      late _TestChannel channel;
      channel = _TestChannel(
        onWrite: (value) {
          final message = jsonDecode(value) as Map<String, dynamic>;
          if (message['type'] != 'hello') return;
          channel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': canSend,
              'bridge': _metadata(),
            }),
          );
          if (canSend && exit) {
            channel.addText(
              _frame({
                'version': 1,
                'type': 'state',
                'bridgeId': _bridgeId,
                'sequence': 1,
                'state': 'exited',
                'exitCode': 17,
              }),
            );
          }
        },
      );
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => channel.session);
      final transport = _bridgeService().connect(
        sessionProvider: () async => _sshSession(client),
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      final error = await transport.errors.first;
      await transport.close();
      return error;
    }

    expect(
      (await run(canSend: false, exit: false)).kind,
      MonkeyMuxAcpBridgeErrorKind.nonWriter,
    );
    expect(
      (await run(canSend: true, exit: true)).kind,
      MonkeyMuxAcpBridgeErrorKind.providerExited,
    );
  });

  test(
    'rejects an oversized input envelope without losing the channel',
    () async {
      expect(monkeyMuxAcpBridgeMaxFrameBytes, 20 * 1024 * 1024);
      const testMaxFrameBytes = 4096;
      final (:transport, :channel) = await _openHistoryTransport(
        _DecodeDiagnostics(),
        maxFrameBytes: testMaxFrameBytes,
      );
      final errors = <MonkeyMuxAcpBridgeException>[];
      final subscription = transport.errors.listen(errors.add);
      addTearDown(subscription.cancel);
      final payload = {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'prompt',
        'params': '',
      };
      final envelopeBytes = utf8
          .encode(_frame({'version': 1, 'type': 'input', 'data': payload}))
          .length;
      payload['params'] = 'x' * (testMaxFrameBytes - envelopeBytes);
      await transport.write(utf8.encode(_frame(payload)));
      expect(channel.writes.last.length, testMaxFrameBytes);
      payload['params'] = '${payload['params']}x';
      final oversized = utf8.encode(_frame(payload));
      expect(oversized.length, lessThan(testMaxFrameBytes));
      await expectLater(
        transport.write(oversized),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (error) => error.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.frameTooLarge,
          ),
        ),
      );
      await transport.write(utf8.encode('{"jsonrpc":"2.0","method":"ping"}\n'));
      expect(
        (_decodeFrame(channel.writes.last)['data']! as Map)['method'],
        'ping',
      );
      expect(channel.writes, hasLength(3));
      expect(transport.isConnected, isTrue);
      expect(errors, isEmpty);
    },
  );

  test('buffers split ACP input and wraps it as bridge input', () async {
    late _TestChannel channel;
    channel = _TestChannel(
      onWrite: (value) {
        final message = jsonDecode(value) as Map<String, dynamic>;
        if (message['type'] == 'hello') {
          channel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(),
            }),
          );
        }
      },
    );
    final client = MockSshClient();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => channel.session);
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
    );
    addTearDown(transport.close);
    await _waitUntil(() => transport.isConnected);
    final input = utf8.encode(
      '{"jsonrpc":"2.0","id":"café","method":"prompt"}\n',
    );

    await transport.write(input.sublist(0, input.length - 4));
    await transport.write(input.sublist(input.length - 4));
    await _waitUntil(
      () => channel.writes
          .map(_decodeFrame)
          .any((message) => message['type'] == 'input'),
    );

    final wrapped = channel.writes
        .map(_decodeFrame)
        .firstWhere((message) => message['type'] == 'input');
    expect(wrapped['data'], containsPair('method', 'prompt'));
  });

  test('sends fresh orchestratorMcp in attach hello and fails closed on errors', () async {
    final client = MockSshClient();
    final hellos = <Map<String, dynamic>>[];
    final channels = <_TestChannel>[];
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          late _TestChannel channel;
          channel = _TestChannel(
            onWrite: (value) {
              final decoded = _decodeFrame(utf8.encode(value));
              if (decoded['type'] != 'hello') return;
              hellos.add(decoded);
              channel.addText(
                _frame({
                  'version': 1,
                  'type': 'hello',
                  'bridgeId': _bridgeId,
                  'clientId': _otherBridgeId,
                  'canSend': true,
                  'bridge': _metadata(),
                }),
              );
            },
          );
          channels.add(channel);
          return channel.session;
        });

    var readFlag = () async => true;
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      orchestratorMcpProvider: () => readFlag(),
      reconnectBackoff: const [Duration(milliseconds: 10)],
    );
    addTearDown(transport.close);

    await _waitUntil(() => hellos.length == 1);
    expect(hellos[0]['orchestratorMcp'], isTrue);

    // Simulate policy toggled off before reconnect.
    readFlag = () async => false;
    await channels.last.stdout.close();
    await _waitUntil(() => hellos.length == 2);
    expect(hellos[1]['orchestratorMcp'], isFalse);
    expect(hellos[1], isNot(contains('orchestratorMcpUnverified')));

    // Simulate storage read error before reconnect -> must fail closed (false).
    readFlag = () async => throw StateError('db unavailable');
    await channels.last.stdout.close();
    await _waitUntil(() => hellos.length == 3);
    expect(hellos[2]['orchestratorMcp'], isFalse);
    expect(hellos[2]['orchestratorMcpUnverified'], isTrue);
    readFlag = () async => true;
    await channels.last.stdout.close();
    await _waitUntil(() => hellos.length == 4);
    expect(hellos[3]['orchestratorMcp'], isTrue);
    expect(hellos[3], isNot(contains('orchestratorMcpUnverified')));
  });

  test('reads orchestratorMcp after channel establishment and completes '
      'handshake leases when hello settles or drops', () async {
    final client = MockSshClient();
    final hellos = <Map<String, dynamic>>[];
    final channels = <_TestChannel>[];
    Completer<SSHSession>? stalledOpen;
    var holdHelloReply = false;
    void Function()? replyPendingHello;

    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          if (stalledOpen != null) {
            final pending = stalledOpen!;
            stalledOpen = null;
            return pending.future;
          }
          late _TestChannel channel;
          channel = _TestChannel(
            onWrite: (value) {
              final decoded = _decodeFrame(utf8.encode(value));
              if (decoded['type'] != 'hello') return;
              hellos.add(decoded);
              void sendReply() {
                channel.addText(
                  _frame({
                    'version': 1,
                    'type': 'hello',
                    'bridgeId': _bridgeId,
                    'clientId': _otherBridgeId,
                    'canSend': true,
                    'bridge': _metadata(),
                  }),
                );
              }

              if (holdHelloReply) {
                replyPendingHello = sendReply;
              } else {
                sendReply();
              }
            },
          );
          channels.add(channel);
          return channel.session;
        });

    var currentEnabled = true;
    var acquireCount = 0;
    final completedLeases = <int>[];
    final cancelledLeases = <int>[];

    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      orchestratorMcpHandshake: () async {
        final index = acquireCount++;
        return OrchestratorMcpHandshakeLease(
          enabled: currentEnabled,
          onComplete: () => completedLeases.add(index),
          onCancel: () => cancelledLeases.add(index),
        );
      },
      reconnectBackoff: const [
        Duration(milliseconds: 10),
        Duration(milliseconds: 10),
      ],
    );
    addTearDown(transport.close);

    // 1. Initial handshake completes lease once bridge replies hello.
    await _waitUntil(() => hellos.length == 1 && completedLeases.length == 1);
    expect(hellos[0]['orchestratorMcp'], isTrue);
    expect(completedLeases, [0]);

    // 2. Stall channel establishment on reconnect; disabling while stalled
    //    must be seen because the policy is read AFTER channel open.
    final pendingOpen = Completer<SSHSession>();
    stalledOpen = pendingOpen;
    await channels.last.stdout.close();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(acquireCount, 1);

    currentEnabled = false;
    late _TestChannel secondChannel;
    secondChannel = _TestChannel(
      onWrite: (value) {
        final decoded = _decodeFrame(utf8.encode(value));
        if (decoded['type'] != 'hello') return;
        hellos.add(decoded);
        void sendReply() {
          secondChannel.addText(
            _frame({
              'version': 1,
              'type': 'hello',
              'bridgeId': _bridgeId,
              'clientId': _otherBridgeId,
              'canSend': true,
              'bridge': _metadata(),
            }),
          );
        }

        if (holdHelloReply) {
          replyPendingHello = sendReply;
        } else {
          sendReply();
        }
      },
    );
    channels.add(secondChannel);
    holdHelloReply = true;
    pendingOpen.complete(secondChannel.session);

    await _waitUntil(() => hellos.length == 2);
    expect(acquireCount, 2);
    expect(hellos[1]['orchestratorMcp'], isFalse);
    // Lease stays active until the bridge's hello reply arrives.
    expect(completedLeases, [0]);

    replyPendingHello!();
    await _waitUntil(() => completedLeases.length == 2);
    expect(completedLeases, [0, 1]);

    // 3. Dropping a channel before hello arrives still completes its lease so
    //    any overlapping revocation is re-applied.
    holdHelloReply = true;
    replyPendingHello = null;
    await channels.last.stdout.close();
    await _waitUntil(() => hellos.length == 3);
    expect(completedLeases, [0, 1]);

    await channels.last.stdout.close();
    await _waitUntil(() => completedLeases.length == 3);
    expect(completedLeases, [0, 1, 2]);
    expect(cancelledLeases, isEmpty);
  });

  test('start acquires orchestratorMcpHandshake after ensureInstalled and '
      'completes the lease once the start RPC finishes', () async {
    final events = <String>[];
    final installGate = Completer<void>();
    final installer = _FakeInstaller(
      const MonkeyMuxInstallation(
        executablePath: '/home/demo/.monkeyssh/bin/monkeymux',
        platform: 'linux-amd64',
        version: '0.1.300',
      ),
      onEnsureInstalled: (_) => installGate.future,
    );
    final mux = _MockMonkeyMuxService();
    final session = _sshSession(MockSshClient())
      ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
      ..remoteMuxSessionName = 'work';
    when(
      () => mux.startAcpBridge(
        session,
        'work',
        providerId: any(named: 'providerId'),
        nativeAcpDefaultStore: any(named: 'nativeAcpDefaultStore'),
        provider: any(named: 'provider'),
        command: any(named: 'command'),
        cwd: any(named: 'cwd'),
        orchestratorMcp: any(named: 'orchestratorMcp'),
        replaceBridgeId: any(named: 'replaceBridgeId'),
      ),
    ).thenAnswer((invocation) async {
      events.add('start:${invocation.namedArguments[#orchestratorMcp]}');
      return TerminalClientCommandResult(
        output: _frame({
          'version': 1,
          'type': 'started',
          'bridgeId': _bridgeId,
        }),
        exitCode: 0,
      );
    });

    final service = MonkeyMuxAcpBridgeService(
      installer: installer,
      monkeyMuxService: mux,
      diagnostics: const NoopDiagnosticsLogger(),
    );

    var currentEnabled = true;
    final startFuture = service.start(
      session: session,
      providerId: 'copilot',
      providerLabel: 'Copilot',
      launchArgv: const ['copilot', '--acp'],
      cwd: '/repo',
      orchestratorMcpHandshake: () async {
        expect(installer.ensureCount, 1);
        events.add('acquire');
        return OrchestratorMcpHandshakeLease(
          enabled: currentEnabled,
          onComplete: () => events.add('complete'),
        );
      },
    );

    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
    currentEnabled = false;
    installGate.complete();

    final result = await startFuture;
    expect(result.bridgeId, _bridgeId);
    expect(events, ['acquire', 'start:false', 'complete']);
  });

  test('input written during reconnect flushes after reattach', () async {
    final client = MockSshClient();
    final channels = <_TestChannel>[];
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          late _TestChannel channel;
          channel = _TestChannel(
            onWrite: (value) {
              if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
              channel.addText(
                _frame({
                  'version': 1,
                  'type': 'hello',
                  'bridgeId': _bridgeId,
                  'clientId': _otherBridgeId,
                  'canSend': true,
                  'bridge': _metadata(),
                }),
              );
            },
          );
          channels.add(channel);
          return channel.session;
        });
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      reconnectBackoff: const [Duration(milliseconds: 20)],
    );
    addTearDown(transport.close);
    await _waitUntil(() => transport.isConnected);
    await channels.single.remoteClose();
    await _waitUntil(() => !transport.isConnected);

    await transport.write(
      utf8.encode(
        '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'})}\n',
      ),
    );

    List<Map<String, Object?>> inputs(_TestChannel channel) => channel.writes
        .map(_decodeFrame)
        .where((message) => message['type'] == 'input')
        .toList();
    await _waitUntil(
      () => channels.length == 2 && inputs(channels[1]).isNotEmpty,
    );
    expect(transport.isConnected, isTrue);
    expect(inputs(channels[0]), isEmpty);
    expect(
      inputs(channels[1]).single['data'],
      containsPair('method', 'initialize'),
    );
  });

  test('a reconnect learns which sessions the agent still has open', () async {
    final client = MockSshClient();
    final channels = <_TestChannel>[];
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          final first = channels.isEmpty;
          late _TestChannel channel;
          channel = _TestChannel(
            onWrite: (value) {
              if (_decodeFrame(utf8.encode(value))['type'] != 'hello') return;
              channel.addText(
                _frame({
                  'version': 1,
                  'type': 'hello',
                  'bridgeId': _bridgeId,
                  'clientId': _otherBridgeId,
                  'canSend': true,
                  'openSessions': ['session-1', if (first) 'session-2'],
                  'bridge': _metadata(),
                }),
              );
            },
          );
          channels.add(channel);
          return channel.session;
        });
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      reconnectBackoff: const [Duration(milliseconds: 20)],
    );
    addTearDown(transport.close);
    await _waitUntil(() => transport.isConnected);
    expect(transport.agentHasOpen('session-2'), isTrue);

    await channels.single.remoteClose();
    await _waitUntil(() => channels.length == 2 && transport.isConnected);
    expect(transport.agentHasOpen('session-1'), isTrue);
    expect(transport.agentHasOpen('session-2'), isFalse);
  });

  test('explicit close only detaches locally and cancels reconnect', () async {
    final client = MockSshClient();
    final commands = <String>[];
    final channel = _TestChannel();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((invocation) async {
          commands.add(invocation.positionalArguments.single as String);
          return channel.session;
        });
    final transport = _bridgeService().connect(
      sessionProvider: () async => _sshSession(client),
      bridgeId: _bridgeId,
      providerId: 'copilot',
      reconnectBackoff: const [Duration(milliseconds: 20)],
      handshakeTimeout: const Duration(milliseconds: 20),
    );
    await _waitUntil(() => commands.isNotEmpty);

    await transport.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(commands, hasLength(1));
    expect(commands.single, isNot(contains("'stop'")));
    expect(channel.localCloseCount, 1);
  });

  test('surfaces failed helper process and cleans up the channel', () async {
    final client = MockSshClient();
    final channel = _TestChannel();
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async {
          scheduleMicrotask(channel.remoteClose);
          return channel.session;
        });
    final service = _bridgeService();

    await expectLater(
      service.list(_sshSession(client)),
      throwsA(
        isA<MonkeyMuxAcpBridgeException>().having(
          (error) => error.kind,
          'kind',
          MonkeyMuxAcpBridgeErrorKind.helperProcess,
        ),
      ),
    );
    expect(channel.localCloseCount, 1);
  });

  test('delivers unsequenced direct output frames without mutating replay sequence', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final received = <Map<String, Object?>>[];
    final sub = transport.incomingFrames.listen(
      (frame) => received.add(frame.message),
    );
    addTearDown(sub.cancel);

    // Deliver sequenced frame #1.
    channel.addText(
      _historyOutput(1, const {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {'sessionId': 's1'},
      }),
    );
    await _waitUntil(() => received.length == 1);
    expect(transport.lastDeliveredSequence, 1);

    // Deliver unsequenced direct responses with omitted sequence (Go omitempty)
    // and explicit sequence: 0.
    channel
      ..addText(
        _frame({
          'version': 1,
          'type': 'output',
          'bridgeId': _bridgeId,
          'data': {
            'jsonrpc': '2.0',
            'id': 'mcp-read-1',
            'result': {'contents': <Object?>[]},
          },
        }),
      )
      ..addText(
        _frame({
          'version': 1,
          'type': 'output',
          'bridgeId': _bridgeId,
          'sequence': 0,
          'data': {
            'jsonrpc': '2.0',
            'id': 'mcp-call-2',
            'result': {'content': <Object?>[]},
          },
        }),
      );
    await _waitUntil(() => received.length == 3);
    expect(received[1]['id'], 'mcp-read-1');
    expect(received[2]['id'], 'mcp-call-2');
    // Sequence cursor stayed at 1!
    expect(transport.lastDeliveredSequence, 1);

    // Next sequenced frame #2 is accepted cleanly without a sequence gap.
    channel.addText(
      _historyOutput(2, const {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {'sessionId': 's1'},
      }),
    );
    await _waitUntil(() => received.length == 4);
    expect(transport.lastDeliveredSequence, 2);
  });

  test('rejects negative output sequence as invalidFrame', () async {
    final diagnostics = _DecodeDiagnostics();
    final (:transport, :channel) = await _openHistoryTransport(diagnostics);
    final failed = transport.errors.first;

    channel.addText(
      _frame({
        'version': 1,
        'type': 'output',
        'bridgeId': _bridgeId,
        'sequence': -1,
        'data': const {
          'jsonrpc': '2.0',
          'id': 1,
          'result': <String, Object?>{},
        },
      }),
    );

    final error = await failed;
    expect(error.kind, MonkeyMuxAcpBridgeErrorKind.invalidFrame);
  });

  group('native chat over the workspace control channel', () {
    // A fake MonkeyMux server on one control channel. With [relay] it relays
    // the bridge itself and answers each bridge hello; without it, it reports
    // a server that predates acp-stream-v1.
    ({
      MonkeyMuxAcpBridgeService bridge,
      MonkeyMuxService mux,
      SshSession session,
      List<String> commands,
      List<_TestChannel> controls,
      List<_TestChannel> sshAttaches,
      List<Map<String, Object?>> streamFrames,
    })
    harness({
      bool relay = true,
      int connectionId = 1801,
      String installedVersion = 'test',
      // Per control connection, in the order they open; the last repeats.
      List<({String version, bool relay})>? servers,
      // The bridge's next output sequence, as its handshake reports it.
      int Function()? nextSequence,
      // Collects the answers to stream opens instead of sending them.
      List<void Function({String? error})>? heldOpens,
    }) {
      final client = MockSshClient();
      final session = _sshSession(client, connectionId: connectionId)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final installer = _FakeInstaller(
        MonkeyMuxInstallation(
          executablePath: '/bin/monkeymux',
          platform: 'darwin-arm64',
          version: installedVersion,
        ),
      );
      final mux = MonkeyMuxService(installer: installer);
      final serverPlan = servers ?? [(version: '0.1.271', relay: relay)];
      final commands = <String>[];
      final controls = <_TestChannel>[];
      final sshAttaches = <_TestChannel>[];
      final streamFrames = <Map<String, Object?>>[];
      String bridgeHello() => _frame({
        'version': 1,
        'type': 'hello',
        'bridgeId': _bridgeId,
        'clientId': _otherBridgeId,
        'canSend': true,
        'bridge': _metadata(
          pendingRequestCount: 0,
          nextSequence: nextSequence?.call() ?? 0,
        ),
      });
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        final command = invocation.positionalArguments.single as String;
        commands.add(command);
        if (command.contains("'acp'")) {
          late _TestChannel attach;
          attach = _TestChannel(
            onWrite: (value) {
              if (_decodeFrame(utf8.encode(value))['type'] == 'hello') {
                attach.addText(bridgeHello());
              }
            },
          );
          sshAttaches.add(attach);
          return attach.session;
        }
        final server =
            serverPlan[controls.length < serverPlan.length
                ? controls.length
                : serverPlan.length - 1];
        final openStreams = <Object?>{};
        final greetings = <Object?, void Function()>{};
        late _TestChannel control;
        control = _TestChannel(
          onWrite: (line) {
            final request = _decodeFrame(utf8.encode(line));
            final type = request['type'];
            if (!server.relay && type == 'acp_stream_open') {
              // A helper that predates the relay rejects the request.
              control.addText(
                _frame({
                  'id': request['id'],
                  'type': 'error',
                  'status': 'error',
                  'error': 'unknown control message',
                }),
              );
              return;
            }
            if (type is String && type.startsWith('acp_stream_')) {
              streamFrames.add(request);
            }
            switch (type) {
              case 'ping':
                control.addText(
                  _frame({'id': request['id'], 'type': 'pong', 'status': 'ok'}),
                );
              case 'acp_stream_open':
                void answer({String? error}) {
                  control.addText(
                    _frame({
                      'id': request['id'],
                      'type': error == null ? 'acp_stream_opened' : 'error',
                      'status': error == null ? 'ok' : 'error',
                      'stream': request['stream'],
                      'error': ?error,
                    }),
                  );
                  final stream = request['stream'];
                  final greeting = greetings.remove(stream);
                  if (error == null) {
                    openStreams.add(stream);
                    greeting?.call();
                  }
                }

                heldOpens == null ? answer() : heldOpens.add(answer);
              case 'acp_stream_write':
                final data = request['data']! as String;
                if (_decodeFrame(utf8.encode(data))['type'] == 'hello') {
                  final reply = bridgeHello();
                  void greet() => control.addText(
                    _frame({
                      'type': 'acp_stream_data',
                      'stream': request['stream'],
                      'data': reply,
                      'bytes': utf8.encode(reply).length,
                    }),
                  );
                  // The server queues input until the stream is open.
                  final stream = request['stream'];
                  openStreams.contains(stream)
                      ? greet()
                      : greetings[stream] = greet;
                }
            }
          },
        );
        controls.add(control);
        control.addText(
          _frame({
            'type': 'hello',
            'status': 'ok',
            'version': server.version,
            'capabilities': [
              if (server.relay) monkeyMuxAcpStreamCapability,
              'output-pace-v1',
            ],
          }),
        );
        return control.session;
      });
      addTearDown(() => mux.clearCache(session.connectionId));
      return (
        bridge: MonkeyMuxAcpBridgeService(
          installer: installer,
          monkeyMuxService: mux,
        ),
        mux: mux,
        session: session,
        commands: commands,
        controls: controls,
        sshAttaches: sshAttaches,
        streamFrames: streamFrames,
      );
    }

    List<Map<String, Object?>> framesOfType(
      List<Map<String, Object?>> frames,
      String type,
    ) => frames.where((frame) => frame['type'] == type).toList();

    test(
      'a watched native window can relay before the shell attaches',
      () async {
        final h = harness(connectionId: 1817);
        h.session
          ..remoteMuxBackend = null
          ..remoteMuxSessionName = null;
        final windows = h.mux
            .watchWindowChanges(h.session, 'work')
            .listen((_) {});
        addTearDown(windows.cancel);
        await _waitUntil(() => h.controls.isNotEmpty);
        h.controls.single.addText(
          _frame({
            'type': 'window_list',
            'status': 'ok',
            'windows': [
              {
                'id': '@1',
                'index': 0,
                'name': 'chat',
                'active': true,
                'nativeAcpBridgeId': _bridgeId,
                'nativeAcpProviderId': 'copilot',
              },
            ],
          }),
        );
        await _waitUntil(
          () =>
              MonkeyMuxService.cachedWindowForAcpBridge([
                h.session.connectionId,
              ], _bridgeId) !=
              null,
        );

        // A different bridge or another connection to the same host still
        // needs its own route.
        expect(await h.mux.openAcpStream(h.session, _otherBridgeId), isNull);
        final sibling = _sshSession(MockSshClient(), connectionId: 1818);
        expect(await h.mux.openAcpStream(sibling, _bridgeId), isNull);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        await _waitUntil(() => transport.isConnected);
        expect(h.sshAttaches, isEmpty);
        expect(h.controls, hasLength(1));
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), hasLength(1));
        expect(MonkeyMuxService.workspaceName(h.session), isNull);

        await transport.close();
        await windows.cancel();
        await _waitUntil(() => h.controls.single.localCloseCount == 1);
        expect(await h.mux.openAcpStream(h.session, _bridgeId), isNull);
      },
    );

    test(
      'a chat skips an earlier connection that has no workspace to relay it',
      () async {
        final h = harness(connectionId: 1822);
        // An earlier connection to the host, with nothing attached yet.
        final first = _sshSession(MockSshClient(), connectionId: 1821);
        final ssh = MockSshService();
        when(() => ssh.getSessionsForHost(h.session.hostId))
            .thenReturn([first, h.session]);
        final container = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(ssh),
            monkeyMuxServiceProvider.overrideWithValue(h.mux),
            monkeyMuxAcpBridgeServiceProvider.overrideWithValue(h.bridge),
          ],
        );
        addTearDown(container.dispose);
        final attached = container
            .read(acpBridgeConnectorProvider)
            .connect(
              hostId: h.session.hostId,
              bridgeId: _bridgeId,
              providerId: 'copilot',
            );
        addTearDown(attached.close);
        await _waitUntil(() => attached.isTransportConnected);
        expect(h.sshAttaches, isEmpty);
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), hasLength(1));
      },
    );

    test('attaches without an SSH channel of its own', () async {
      final h = harness();
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);
      await _waitUntil(() => transport.isConnected);

      expect(h.commands, [contains('control')]);
      expect(h.sshAttaches, isEmpty);
      final open = framesOfType(h.streamFrames, 'acp_stream_open').single;
      expect(open['bridgeId'], _bridgeId);
      // The bridge's reply was acknowledged, so the server may send more.
      await _waitUntil(
        () => framesOfType(h.streamFrames, 'acp_stream_ack').isNotEmpty,
      );
      expect(
        framesOfType(
          h.streamFrames,
          'acp_stream_ack',
        ).fold<int>(0, (sum, frame) => sum + (frame['bytes']! as int)),
        greaterThan(0),
      );

      await transport.write(
        utf8.encode(
          '${jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'})}\n',
        ),
      );
      Map<String, Object?>? input() =>
          framesOfType(h.streamFrames, 'acp_stream_write')
              .map(
                (frame) => _decodeFrame(utf8.encode(frame['data']! as String)),
              )
              .where((message) => message['type'] == 'input')
              .firstOrNull;
      await _waitUntil(() => input() != null);
      expect(input()!['data'], containsPair('method', 'initialize'));

      await transport.close();
      expect(framesOfType(h.streamFrames, 'acp_stream_close'), [
        containsPair('stream', open['stream']),
      ]);
      expect(h.controls.single.localCloseCount, 0);
    });

    test('says hello without waiting for the stream to open', () async {
      final opens = <void Function({String? error})>[];
      final h = harness(connectionId: 1821, heldOpens: opens);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);
      await _waitUntil(
        () => framesOfType(h.streamFrames, 'acp_stream_write').isNotEmpty,
      );
      expect(opens, hasLength(1));
      expect(h.streamFrames.take(2).map((frame) => frame['type']), [
        'acp_stream_open',
        'acp_stream_write',
      ]);
      opens.single();
      await _waitUntil(() => transport.isConnected);
    });

    test('a chat closed while its stream opens closes it once open', () async {
      final opens = <void Function({String? error})>[];
      final h = harness(connectionId: 1822, heldOpens: opens);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      await _waitUntil(() => opens.isNotEmpty);
      await transport.close();
      await pumpEventQueue();
      // The server would drop the stream without answering, and the control
      // channel would be recycled for a request that timed out.
      expect(framesOfType(h.streamFrames, 'acp_stream_close'), isEmpty);
      opens.single();
      await _waitUntil(
        () => framesOfType(h.streamFrames, 'acp_stream_close').isNotEmpty,
      );
      expect(framesOfType(h.streamFrames, 'acp_stream_close'), hasLength(1));
      expect(h.controls.single.localCloseCount, 0);
    });

    test('retries a stream the server could not open', () async {
      final opens = <void Function({String? error})>[];
      final h = harness(connectionId: 1823, heldOpens: opens);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
        reconnectBackoff: const [Duration.zero],
      );
      addTearDown(transport.close);
      await _waitUntil(() => opens.isNotEmpty);
      opens.single(error: 'ACP bridge is not running');
      await _waitUntil(() => opens.length == 2);
      expect(framesOfType(h.streamFrames, 'acp_stream_close'), isEmpty);
      final failed = transport.errors.first;
      opens.last(error: 'ACP bridge is not running');
      expect((await failed).kind, MonkeyMuxAcpBridgeErrorKind.sshChannel);
      expect(h.sshAttaches, isEmpty);
    });

    test(
      'returns exactly the credit it was sent as output is consumed',
      () async {
        final h = harness(connectionId: 1805);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        var received = 0;
        final frames = transport.incomingFrames.listen((_) => received += 1);
        addTearDown(frames.cancel);
        await _waitUntil(() => transport.isConnected);
        final stream = framesOfType(
          h.streamFrames,
          'acp_stream_open',
        ).single['stream'];
        int acknowledged() => framesOfType(
          h.streamFrames,
          'acp_stream_ack',
        ).fold<int>(0, (sum, frame) => sum + (frame['bytes']! as int));
        await _waitUntil(() => acknowledged() > 0);
        var sent = acknowledged();

        // Frames larger than one 32 KiB pump turn are consumed in pieces.
        for (var sequence = 1; sequence <= 3; sequence++) {
          final output = _historyOutput(sequence, {
            'jsonrpc': '2.0',
            'method': 'tail',
            'params': {'pad': 'p' * (300 * 1024)},
          });
          final bytes = utf8.encode(output).length;
          sent += bytes;
          h.controls.single.addText(
            _frame({
              'type': 'acp_stream_data',
              'stream': stream,
              'data': output,
              'bytes': bytes,
            }),
          );
        }
        await _waitUntil(
          () => received == 3,
          timeout: const Duration(seconds: 10),
        );
        await _waitUntil(() => acknowledged() == sent);
      },
    );

    test(
      'an untouched chat stays live and costs almost no upstream traffic',
      () async {
        final level = UserEngagementMonitor.instance.level;
        addTearDown(() => level.value = UserEngagement.interacting);
        final h = harness(connectionId: 1815);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        var received = 0;
        final frames = transport.incomingFrames.listen((_) => received += 1);
        addTearDown(frames.cancel);
        await _waitUntil(() => transport.isConnected);
        final stream = framesOfType(
          h.streamFrames,
          'acp_stream_open',
        ).single['stream'];
        expect(framesOfType(h.streamFrames, 'acp_stream_pace'), isEmpty);

        level.value = UserEngagement.watching;
        h.mux.syncWhatIsShown();
        await pumpEventQueue();
        expect(framesOfType(h.streamFrames, 'acp_stream_pace'), isEmpty);

        Future<void> receive(int sequence, {int padding = 100}) async {
          final output = _historyOutput(sequence, {
            'jsonrpc': '2.0',
            'method': 'tail',
            'params': {'pad': 'p' * padding},
          });
          h.controls.single.addText(
            _frame({
              'type': 'acp_stream_data',
              'stream': stream,
              'data': output,
              'bytes': utf8.encode(output).length,
            }),
          );
          await _waitUntil(() => received == sequence);
          await pumpEventQueue();
        }

        await receive(1);
        h.streamFrames.clear();
        for (var sequence = 2; sequence <= 40; sequence++) {
          await receive(sequence);
        }
        expect(h.streamFrames, isEmpty);

        // The server never runs out of credit.
        await receive(41, padding: 80 * 1024);
        expect(
          framesOfType(h.streamFrames, 'acp_stream_ack').single['bytes'],
          greaterThan(80 * 1024),
        );

        level.value = UserEngagement.away;
        h.mux.syncWhatIsShown();
        h.mux.syncWhatIsShown();
        await pumpEventQueue();
        expect(framesOfType(h.streamFrames, 'acp_stream_pace'), [
          containsPair('paceMs', 10000),
        ]);
        h.streamFrames.clear();

        level.value = UserEngagement.interacting;
        h.mux.syncWhatIsShown();
        await pumpEventQueue();
        expect(
          framesOfType(h.streamFrames, 'acp_stream_pace').single,
          isNot(contains('paceMs')),
        );
        await receive(42);
        final acks = framesOfType(h.streamFrames, 'acp_stream_write').map(
          (frame) => _decodeFrame(utf8.encode(frame['data']! as String))['ack'],
        );
        expect(acks.last, 42);
      },
    );

    test(
      'reattaches through a new stream after the control channel drops',
      () async {
        final h = harness(connectionId: 1802);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
          reconnectBackoff: const [Duration(milliseconds: 20)],
        );
        addTearDown(transport.close);
        await _waitUntil(() => transport.isConnected);

        await h.controls.single.remoteClose();
        await _waitUntil(
          () =>
              h.controls.length == 2 &&
              framesOfType(h.streamFrames, 'acp_stream_open').length == 2,
        );
        await _waitUntil(() => transport.isConnected);
        final opens = framesOfType(h.streamFrames, 'acp_stream_open');
        expect(opens[1]['stream'], isNot(opens[0]['stream']));
        expect(h.sshAttaches, isEmpty);
      },
    );

    test(
      'writeMessage sends decoded prompt directly and enforces maxPayloadBytes',
      () async {
        final h = harness(connectionId: 1806);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        await _waitUntil(() => transport.isConnected);

        final rejected = await transport.writeMessage(const {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'session/prompt',
          'params': {'sessionId': 's1', 'prompt': 'too large'},
        }, maxPayloadBytes: 16);
        expect(rejected, isFalse);

        final accepted = await transport.writeMessage(const {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'session/prompt',
          'params': {'sessionId': 's1', 'prompt': 'hello'},
        }, maxPayloadBytes: 1024);
        expect(accepted, isTrue);

        await _waitUntil(
          () => framesOfType(
            h.streamFrames,
            'acp_stream_write',
          ).any((frame) => (frame['data']! as String).contains('"hello"')),
        );
        final writeData = framesOfType(
          h.streamFrames,
          'acp_stream_write',
        ).map((frame) => frame['data']! as String).join();
        final decoded = jsonDecode(
          writeData.trim().split('\n').last,
        ) as Map<String, Object?>;
        expect(decoded['type'], 'input');
        expect(
          (decoded['data']! as Map<String, Object?>)['method'],
          'session/prompt',
        );
      },
    );

    test('oversized outbound message on decoded-output transport leaves AcpJsonRpcConnection open', () async {
      final h = harness(connectionId: 1807);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      final connection = AcpJsonRpcConnection(
        transport: transport,
        maxFrameSize: 128,
      );
      addTearDown(connection.close);
      await _waitUntil(() => transport.isConnected);

      await expectLater(
        connection.notify('session/prompt', params: {'text': 'x' * 256}),
        throwsA(isA<AcpProtocolException>()),
      );
      expect(connection.isClosed, isFalse);

      // Connection remains usable for subsequent messages.
      await connection.notify('session/prompt', params: {'text': 'ok'});
      await _waitUntil(
        () => framesOfType(
          h.streamFrames,
          'acp_stream_write',
        ).any((frame) => (frame['data']! as String).contains('"ok"')),
      );
    });

    group('history load on a worker', () {
      const sessionId = 'session-1';
      Map<String, Object?> update(Map<String, Object?> update) => {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {'sessionId': sessionId, 'update': update},
      };
      Map<String, Object?> chunk(String text) => {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      };
      Map<String, Object?> tool(int id, String status) => {
        'sessionUpdate': id.isEven ? 'tool_call' : 'tool_call_update',
        'toolCallId': 'tool-${id ~/ 2}',
        'title': 'Run "it" <$id> & more',
        'status': status,
      };
      const usage = <String, Object?>{
        'sessionUpdate': 'usage_update',
        'used': 5,
        'size': 100,
      };
      // The server writes a stream's data in this field order, which is what
      // lets the client route the line without decoding it.
      String serverLine(Object? stream, String data) =>
          '{"type":"acp_stream_data","data":${jsonEncode(data)},'
          '"stream":${jsonEncode(stream)},'
          '"bytes":${utf8.encode(data).length}}\n';
      List<Object?> reference(Iterable<Map<String, Object?>> updates) {
        final builder = AcpTimelineBuilder(recordTimestamps: false);
        for (final update in updates) {
          builder.apply(
            AcpSessionUpdate.fromJson(update),
            createSnapshot: false,
            recordTimestamps: false,
          );
        }
        return describeAcpTimeline(builder.snapshot());
      }

      test(
        'builds the transcript there and commits every frame here',
        () async {
          final h = harness(connectionId: 1810);
          final transport = h.bridge.connect(
            sessionProvider: () async => h.session,
            bridgeId: _bridgeId,
            providerId: 'copilot',
          );
          addTearDown(transport.close);
          final received = <Map<String, Object?>>[];
          final frames = transport.incomingFrames.listen(
            (frame) => received.add(frame.message),
          );
          addTearDown(frames.cancel);
          await _waitUntil(() => transport.isConnected);
          final stream = framesOfType(
            h.streamFrames,
            'acp_stream_open',
          ).single['stream'];
          int acknowledged() => framesOfType(
            h.streamFrames,
            'acp_stream_ack',
          ).fold<int>(0, (sum, frame) => sum + (frame['bytes']! as int));
          await _waitUntil(() => acknowledged() > 0);
          var sent = acknowledged();
          void send(String wire, {int pieces = 1}) {
            // Cut anywhere, as the server does: frames straddle control lines.
            final size = (wire.length / pieces).ceil();
            for (var at = 0; at < wire.length; at += size) {
              final data = wire.substring(
                at,
                (at + size).clamp(0, wire.length),
              );
              sent += utf8.encode(data).length;
              // Every third line is valid but not in the server's field
              // order, so it is decoded here and must still keep its place.
              h.controls.single.addText(
                (at ~/ size) % 3 == 2
                    ? _frame({
                        'type': 'acp_stream_data',
                        'stream': stream,
                        'data': data,
                        'bytes': utf8.encode(data).length,
                      })
                    : serverLine(stream, data),
              );
            }
          }

          // Before the load, and half a frame the load starts in the middle of.
          final first = _historyOutput(2, update(chunk('first of the load')));
          send(_historyOutput(1, update(usage)) + first.substring(0, 40));
          await _waitUntil(() => received.length == 1);

          AcpTimelineBuilder? timeline;
          var absorbedCount = -1;
          var receivedAtHandover = -1;
          final load = transport.beginHistoryLoad(
            sessionId: sessionId,
            loadRequestId: 7,
            maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
            childParents: const {},
            toolCallDefaults: const {},
            onChildSession: (_, _) => false,
            onTimeline: (built, count) {
              timeline = built;
              absorbedCount = count;
              receivedAtHandover = received.length;
            },
          );
          expect(load, isNotNull);

          final history = <Map<String, Object?>>[
            chunk('first of the load'),
            for (var i = 0; i < 400; i++)
              if (i % 5 == 0)
                tool(i ~/ 5, i % 10 == 0 ? 'pending' : 'completed')
              else
                chunk('Chunk $i with "quotes", \\ and émoji 🐒\r\n'),
          ];
          final wire = StringBuffer(first.substring(40));
          var sequence = 2;
          for (final entry in history.skip(1)) {
            wire.write(_historyOutput(++sequence, update(entry)));
            if (sequence == 200) {
              wire.write(_historyOutput(++sequence, update(usage)));
            }
          }
          wire
            ..write(
              _historyOutput(++sequence, {
                'jsonrpc': '2.0',
                'id': 7,
                'result': <String, Object?>{},
              }),
            )
            ..write(_historyOutput(++sequence, update(chunk('live'))));
          send(wire.toString(), pieces: 37);

          // The session controller ends the load once its response arrives.
          await _waitUntil(() => received.any((frame) => frame['id'] == 7));
          await load!.finish();
          expect(absorbedCount, history.length);
          expect(describeAcpTimeline(timeline!.snapshot()), reference(history));
          // Only the state update and the response had reached the listener
          // when the timeline was handed over; the live update came after.
          expect(receivedAtHandover, 3);
          await _waitUntil(() => received.length == 4);
          expect(received[1]['params'], containsPair('update', usage));
          expect(received[2]['id'], 7);
          expect((received[3]['params']! as Map)['update'], chunk('live'));
          expect(transport.lastDeliveredSequence, sequence);
          // Every byte was credited back, and the bridge heard the last ack.
          await _waitUntil(() => acknowledged() == sent);
          await _waitUntil(
            () => framesOfType(h.streamFrames, 'acp_stream_write').any((frame) {
              final written = _decodeFrame(
                utf8.encode(frame['data']! as String),
              );
              return written['type'] == 'ack' && written['ack'] == sequence;
            }),
          );

          // The transport is back to decoding here.
          send(_historyOutput(++sequence, update(chunk('later'))));
          await _waitUntil(() => received.length == 5);
          await _waitUntil(() => acknowledged() == sent);
        },
      );

      test('applies a resent update once when the channel drops', () async {
        var bridgeNextSequence = 0;
        final h = harness(
          connectionId: 1811,
          nextSequence: () => bridgeNextSequence,
        );
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
          reconnectBackoff: const [Duration(milliseconds: 20)],
        );
        addTearDown(transport.close);
        final received = <Map<String, Object?>>[];
        final frames = transport.incomingFrames.listen(
          (frame) => received.add(frame.message),
        );
        addTearDown(frames.cancel);
        await _waitUntil(() => transport.isConnected);
        AcpTimelineBuilder? timeline;
        final load = transport.beginHistoryLoad(
          sessionId: sessionId,
          loadRequestId: 7,
          maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
          childParents: const {},
          toolCallDefaults: const {},
          onChildSession: (_, _) => false,
          onTimeline: (built, _) => timeline = built,
        )!;
        final history = [for (var i = 1; i <= 60; i++) chunk('Chunk $i. ')];
        String output(int sequence) => sequence <= history.length
            ? _historyOutput(sequence, update(history[sequence - 1]))
            : _historyOutput(sequence, {
                'jsonrpc': '2.0',
                'id': 7,
                'result': <String, Object?>{},
              });
        var stream = framesOfType(
          h.streamFrames,
          'acp_stream_open',
        ).single['stream'];
        h.controls.single.addText(
          serverLine(stream, [for (var i = 1; i <= 40; i++) output(i)].join()),
        );
        // The channel drops with frames the worker read still uncommitted
        // here, or not; either way the bridge resends from the last ack.
        bridgeNextSequence = 62;
        await h.controls.single.remoteClose();
        await _waitUntil(
          () =>
              h.controls.length == 2 &&
              framesOfType(h.streamFrames, 'acp_stream_open').length == 2,
        );
        await _waitUntil(() => transport.isConnected);
        stream = framesOfType(h.streamFrames, 'acp_stream_open').last['stream'];
        final resumeAt = transport.lastDeliveredSequence + 1;
        h.controls.last.addText(
          serverLine(
            stream,
            [for (var i = resumeAt; i <= history.length + 1; i++) output(i)]
                .join(),
          ),
        );
        await _waitUntil(() => received.any((frame) => frame['id'] == 7));
        await load.finish();
        expect(describeAcpTimeline(timeline!.snapshot()), reference(history));
        expect(received.single['id'], 7);
        expect(transport.lastDeliveredSequence, history.length + 1);
      });

      test(
        'asks about each child session where the history names it',
        () async {
          final h = harness(connectionId: 1814);
          final transport = h.bridge.connect(
            sessionProvider: () async => h.session,
            bridgeId: _bridgeId,
            providerId: 'copilot',
          );
          addTearDown(transport.close);
          final received = <Map<String, Object?>>[];
          final frames = transport.incomingFrames.listen(
            (frame) => received.add(frame.message),
          );
          addTearDown(frames.cancel);
          await _waitUntil(() => transport.isConnected);
          final stream = framesOfType(
            h.streamFrames,
            'acp_stream_open',
          ).single['stream'];
          int acknowledged() => framesOfType(
            h.streamFrames,
            'acp_stream_ack',
          ).fold<int>(0, (sum, frame) => sum + (frame['bytes']! as int));
          await _waitUntil(() => acknowledged() > 0);
          var sent = acknowledged();
          Map<String, Object?> of(
            String session,
            Map<String, Object?> update,
          ) => {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {'sessionId': session, 'update': update},
          };
          Map<String, Object?> subagent(String child) => {
            'sessionUpdate': 'subagent_update',
            'sessionId': child,
            'title': 'Helper',
          };
          final history = [
            (sessionId, chunk('Root. ')),
            (sessionId, usage),
            (sessionId, subagent('kid')),
            ('kid', chunk('Kid. ')),
            (sessionId, subagent('stranger')),
            ('stranger', chunk('Not ours.')),
            ('kid', subagent('grandkid')),
            ('grandkid', chunk('Grandkid.')),
            (sessionId, chunk('Done.')),
          ];
          AcpTimelineBuilder? timeline;
          final asked = <(String, String, int, int)>[];
          final load = transport.beginHistoryLoad(
            sessionId: sessionId,
            loadRequestId: 7,
            maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
            childParents: const {},
            toolCallDefaults: const {},
            onChildSession: (parent, child) {
              asked.add((
                parent,
                child,
                received.length,
                transport.lastDeliveredSequence,
              ));
              return child != 'stranger';
            },
            onTimeline: (built, _) => timeline = built,
          )!;
          final wire = StringBuffer();
          for (final (index, (session, entry)) in history.indexed) {
            wire.write(_historyOutput(index + 1, of(session, entry)));
          }
          wire.write(
            _historyOutput(history.length + 1, {
              'jsonrpc': '2.0',
              'id': 7,
              'result': <String, Object?>{},
            }),
          );
          final text = wire.toString();
          final size = (text.length / 7).ceil();
          for (var at = 0; at < text.length; at += size) {
            final data = text.substring(at, (at + size).clamp(0, text.length));
            sent += utf8.encode(data).length;
            h.controls.single.addText(serverLine(stream, data));
          }
          await _waitUntil(() => received.any((frame) => frame['id'] == 7));
          await load.finish();
          // Each child is asked about once everything before its announcement
          // is handled here, and before anything after it is read.
          expect(asked, [
            (sessionId, 'kid', 1, 2),
            (sessionId, 'stranger', 1, 4),
            ('kid', 'grandkid', 2, 6),
          ]);
          final expected = AcpTimelineBuilder(recordTimestamps: false);
          for (final (session, entry) in history) {
            if (session == 'stranger' ||
                entry == usage ||
                entry['sessionId'] == 'stranger') {
              continue;
            }
            expected.apply(
              AcpSessionUpdate.fromJson(entry),
              createSnapshot: false,
              childSessionId: session == sessionId ? null : session,
              recordTimestamps: false,
            );
          }
          expect(
            describeAcpTimeline(timeline!.snapshot()),
            describeAcpTimeline(expected.snapshot()),
          );
          // The refused child's update is left to whoever owns that session.
          expect(received, hasLength(3));
          expect((received[1]['params']! as Map)['sessionId'], 'stranger');
          expect(transport.lastDeliveredSequence, history.length + 1);
          await _waitUntil(() => acknowledged() == sent);
        },
      );

      test('ends before a child the controller wants to take itself', () async {
        final h = harness(connectionId: 1815);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        final received = <Map<String, Object?>>[];
        final frames = transport.incomingFrames.listen(
          (frame) => received.add(frame.message),
        );
        addTearDown(frames.cancel);
        await _waitUntil(() => transport.isConnected);
        final stream = framesOfType(
          h.streamFrames,
          'acp_stream_open',
        ).single['stream'];
        AcpTimelineBuilder? timeline;
        var asked = 0;
        final load = transport.beginHistoryLoad(
          sessionId: sessionId,
          loadRequestId: 7,
          maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
          childParents: const {},
          toolCallDefaults: const {},
          onChildSession: (_, _) {
            asked += 1;
            return null;
          },
          onTimeline: (built, _) {
            timeline = built;
            expect(received, isEmpty);
          },
        )!;
        final announcement = update({
          'sessionUpdate': 'subagent_update',
          'sessionId': 'kid',
        });
        h.controls.single.addText(
          serverLine(
            stream,
            _historyOutput(1, update(chunk('Before.'))) +
                _historyOutput(2, announcement) +
                _historyOutput(3, update(chunk('After.'))),
          ),
        );
        // The transport ends the worker itself.
        await _waitUntil(() => timeline != null);
        await load.finish();
        expect(asked, 1);
        expect(
          describeAcpTimeline(timeline!.snapshot()),
          reference([chunk('Before.')]),
        );
        // The announcement and what follows it are handled here, in order.
        await _waitUntil(() => received.length == 2);
        expect(received.first['params'], announcement['params']);
        expect(transport.lastDeliveredSequence, 3);
      });

      test(
        'hands back a partial transcript when the load is abandoned',
        () async {
          final h = harness(connectionId: 1812);
          final transport = h.bridge.connect(
            sessionProvider: () async => h.session,
            bridgeId: _bridgeId,
            providerId: 'copilot',
          );
          addTearDown(transport.close);
          final received = <Map<String, Object?>>[];
          final frames = transport.incomingFrames.listen(
            (frame) => received.add(frame.message),
          );
          addTearDown(frames.cancel);
          await _waitUntil(() => transport.isConnected);
          final stream = framesOfType(
            h.streamFrames,
            'acp_stream_open',
          ).single['stream'];
          AcpTimelineBuilder? timeline;
          final load = transport.beginHistoryLoad(
            sessionId: sessionId,
            loadRequestId: 7,
            maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
            childParents: const {},
            toolCallDefaults: const {},
            onChildSession: (_, _) => false,
            onTimeline: (built, _) => timeline = built,
          )!;
          // Only one history load runs on a worker at a time.
          expect(
            transport.beginHistoryLoad(
              sessionId: 'other',
              loadRequestId: 8,
              maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
              childParents: const {},
              toolCallDefaults: const {},
              onChildSession: (_, _) => false,
              onTimeline: (_, _) {},
            ),
            isNull,
          );
          final whole = _historyOutput(1, update(chunk('whole')));
          final cut = _historyOutput(2, update(chunk('cut in two')));
          h.controls.single.addText(
            serverLine(stream, whole + cut.substring(0, 30)),
          );
          await _waitUntil(() => transport.lastDeliveredSequence == 1);
          await load.finish();
          expect(
            describeAcpTimeline(timeline!.snapshot()),
            reference([chunk('whole')]),
          );
          // The half frame the worker held continues here.
          h.controls.single.addText(serverLine(stream, cut.substring(30)));
          await _waitUntil(() => received.length == 1);
          expect(
            (received.single['params']! as Map)['update'],
            chunk('cut in two'),
          );
          expect(transport.lastDeliveredSequence, 2);
        },
      );

      test('ends with the transport', () async {
        final h = harness(connectionId: 1813);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        await _waitUntil(() => transport.isConnected);
        var handedOver = false;
        final load = transport.beginHistoryLoad(
          sessionId: sessionId,
          loadRequestId: 7,
          maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
          childParents: const {},
          toolCallDefaults: const {},
          onChildSession: (_, _) => false,
          onTimeline: (_, _) => handedOver = true,
        )!;
        await transport.close();
        await load.finish();
        expect(handedOver, isTrue);
      });

      group('with tool cards sent as what changed', () {
        Map<String, Object?> card(int step, {String id = 'tool'}) => {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': id,
          'title': 'Build',
          'status': 'in_progress',
          'content': [
            {
              'type': 'content',
              'content': {
                'type': 'text',
                'text': [
                  for (var line = 0; line <= step; line++) 'é line $line\n',
                ].join(),
              },
            },
          ],
        };

        /// A transport with [before] received, and a load that began then.
        Future<
          ({
            MonkeyMuxAcpTransport transport,
            List<Map<String, Object?>> received,
            AcpHistoryLoad load,
            AcpTimelineBuilder? Function() timeline,
            void Function(String wire) send,
            Future<void> Function() reopen,
            List<Map<String, Object?>> Function() hellos,
          })
        >
        begin(int connectionId, List<String> before, {String? refused}) async {
          var next = 0;
          final h = harness(
            connectionId: connectionId,
            nextSequence: () => next,
          );
          final transport = h.bridge.connect(
            sessionProvider: () async => h.session,
            bridgeId: _bridgeId,
            providerId: 'copilot',
            reconnectBackoff: const [Duration(milliseconds: 20)],
          );
          addTearDown(transport.close);
          final received = <Map<String, Object?>>[];
          final frames = transport.incomingFrames.listen(
            (frame) => received.add(frame.message),
          );
          addTearDown(frames.cancel);
          await _waitUntil(() => transport.isConnected);
          void send(String wire) => h.controls.last.addText(
            serverLine(
              framesOfType(h.streamFrames, 'acp_stream_open').last['stream'],
              wire,
            ),
          );
          if (refused != null) {
            next = 100;
            send(refused);
            await _waitUntil(
              () => framesOfType(h.streamFrames, 'acp_stream_open').length == 2,
            );
            await _waitUntil(() => transport.isConnected);
          }
          before.forEach(send);
          await _waitUntil(() => received.length == before.length);
          next = 100;
          AcpTimelineBuilder? timeline;
          final load = transport.beginHistoryLoad(
            sessionId: sessionId,
            loadRequestId: 7,
            maxFrameBytes: acpJsonRpcDefaultMaxFrameBytes,
            childParents: const {},
            toolCallDefaults: const {},
            onChildSession: (_, _) => false,
            onTimeline: (built, _) => timeline = built,
          )!;
          return (
            transport: transport,
            received: received,
            load: load,
            timeline: () => timeline,
            send: send,
            reopen: () async {
              final opens = framesOfType(
                h.streamFrames,
                'acp_stream_open',
              ).length;
              await h.controls.last.remoteClose();
              await _waitUntil(
                () =>
                    framesOfType(h.streamFrames, 'acp_stream_open').length ==
                    opens + 1,
              );
              await _waitUntil(() => transport.isConnected);
            },
            hellos: () => [
              for (final frame in framesOfType(
                h.streamFrames,
                'acp_stream_write',
              ))
                for (final line in const LineSplitter().convert(
                  frame['data']! as String,
                ))
                  if (_decodeFrame(utf8.encode(line)) case final written
                      when written['type'] == 'hello')
                    written,
            ],
          );
        }

        List<Object?> updates(List<Map<String, Object?>> received) => [
          for (final frame in received)
            (frame['params'] as Map<String, Object?>?)?['update'],
        ];
        final loaded = {
          'jsonrpc': '2.0',
          'id': 7,
          'result': <String, Object?>{},
        };

        test('reads on from the cards here, and hands them back', () async {
          final bridge = _CardSender();
          final h = await begin(1830, [
            bridge.send(1, update(card(20))),
            bridge.send(2, update(card(21))),
          ]);
          h.send(
            bridge.send(3, update(card(22))) +
                bridge.send(4, update(card(20, id: 'other')), slot: 1) +
                bridge.send(5, update(card(21, id: 'other')), slot: 1),
          );
          // What follows the answer goes back unread, some of it cut.
          final after =
              bridge.send(7, update(card(23))) +
              bridge.send(8, update(card(22, id: 'other')), slot: 1);
          h
            ..send(_historyOutput(6, loaded) + after.substring(0, 300))
            ..send(after.substring(300) + bridge.send(9, update(card(24))));
          await _waitUntil(() => h.received.any((frame) => frame['id'] == 7));
          await h.load.finish();
          expect(
            describeAcpTimeline(h.timeline()!.snapshot()),
            reference([card(22), card(20, id: 'other'), card(21, id: 'other')]),
          );
          h.send(bridge.send(10, update(card(23, id: 'other')), slot: 1));
          await _waitUntil(() => h.received.length == 7);
          expect(updates(h.received), [
            card(20),
            card(21),
            null,
            card(23),
            card(22, id: 'other'),
            card(24),
            card(23, id: 'other'),
          ]);
          expect(h.transport.lastDeliveredSequence, 10);
          expect(h.hellos(), hasLength(1));
        });

        test('goes on here when the load is abandoned', () async {
          final bridge = _CardSender();
          final h = await begin(1831, [bridge.send(1, update(card(20)))]);
          final first = bridge.send(2, update(card(21)));
          final cut = bridge.send(3, update(card(22)));
          h.send(first + cut.substring(0, 250));
          await _waitUntil(() => h.transport.lastDeliveredSequence == 2);
          final finished = h.load.finish();
          h.send(cut.substring(250) + bridge.send(4, update(card(23))));
          await finished;
          expect(
            describeAcpTimeline(h.timeline()!.snapshot()),
            reference([card(21)]),
          );
          await _waitUntil(() => h.received.length == 3);
          expect(updates(h.received), [card(20), card(22), card(23)]);
          expect(h.hellos(), hasLength(1));
        });

        for (final (name, abandoned) in [
          ('during the load', false),
          ('as the load ends', true),
        ]) {
          test('starts over when the channel drops $name', () async {
            final old = _CardSender();
            final h = await begin(abandoned ? 1832 : 1833, [
              old.send(1, update(card(20))),
            ]);
            // The end of the next change never arrives.
            h.send(
              old.send(2, update(card(21))) +
                  old.send(3, update(card(22))).substring(0, 250),
            );
            await _waitUntil(() => h.transport.lastDeliveredSequence == 2);
            final finished = abandoned ? h.load.finish() : null;
            await h.reopen();
            expect(h.hellos().last['lastAck'], 2);
            expect(
              h.hellos().last['capabilities'],
              contains(monkeyMuxAcpCardDeltasCapability),
            );
            final bridge = _CardSender();
            h.send(
              bridge.send(3, update(card(22))) +
                  bridge.send(4, update(card(23))),
            );
            await _waitUntil(() => h.transport.lastDeliveredSequence == 4);
            await (finished ?? h.load.finish());
            h.send(bridge.send(5, update(card(24))));
            await _waitUntil(() => h.transport.lastDeliveredSequence == 5);
            expect(
              [
                ...describeAcpTimeline(h.timeline()!.snapshot()),
                ...updates(h.received),
              ],
              abandoned
                  ? [
                      ...reference([card(21)]),
                      card(20),
                      card(22),
                      card(23),
                      card(24),
                    ]
                  : [
                      ...reference([card(21), card(22), card(23)]),
                      card(20),
                      card(24),
                    ],
            );
            expect(h.hellos(), hasLength(2));
          });

          test('takes no change to a card of a channel lost $name', () async {
            final old = _CardSender();
            final h = await begin(abandoned ? 1835 : 1836, [
              old.send(1, update(card(20))),
            ]);
            h.send(old.send(2, update(card(21))));
            await _waitUntil(() => h.transport.lastDeliveredSequence == 2);
            final finished = abandoned ? h.load.finish() : null;
            await h.reopen();
            h.send(old.send(3, update(card(22))));
            await _waitUntil(() => h.hellos().length == 3);
            expect(h.hellos().last['lastAck'], 2);
            await (finished ?? h.load.finish());
          });
        }

        test('takes no frame for a change once one was refused', () async {
          final lookalike = _CardSender.lookalike(1, update(card(20)));
          final h = await begin(1837, [lookalike], refused: lookalike);
          h.send(
            _CardSender.lookalike(2, update(card(21))) +
                _historyOutput(3, loaded),
          );
          await _waitUntil(() => h.received.any((frame) => frame['id'] == 7));
          await h.load.finish();
          expect(
            describeAcpTimeline(h.timeline()!.snapshot()),
            reference([card(21)]),
          );
          h.send(_CardSender.lookalike(4, update(card(22))));
          await _waitUntil(() => h.received.length == 3);
          expect(updates(h.received), [card(20), null, card(22)]);
          expect(h.hellos(), hasLength(2));
        });

        test('attaches again when a change does not fit', () async {
          final bridge = _CardSender();
          final h = await begin(1834, [bridge.send(1, update(card(20)))]);
          final good = bridge.send(2, update(card(21)));
          bridge.lose(0);
          h.send(
            good +
                bridge.send(3, update(card(22))) +
                _historyOutput(4, update(card(23))),
          );
          await _waitUntil(() => h.hellos().length == 2);
          await _waitUntil(() => h.transport.isConnected);
          expect(h.hellos().last['lastAck'], 2);
          expect(
            h.hellos().last['capabilities'],
            isNot(contains(monkeyMuxAcpCardDeltasCapability)),
          );
          h.send(
            _historyOutput(3, update(card(22))) +
                _historyOutput(4, update(card(23))) +
                _historyOutput(5, loaded),
          );
          await _waitUntil(() => h.received.any((frame) => frame['id'] == 7));
          await h.load.finish();
          expect(
            describeAcpTimeline(h.timeline()!.snapshot()),
            reference([card(21)]),
          );
          expect(updates(h.received), [card(20), card(22), card(23), null]);
          expect(h.transport.lastDeliveredSequence, 5);
        });
      });
    });

    group('tool cards sent as what changed', () {
      Map<String, Object?> card(int lines) => {
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': 'session-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'tool',
            'rawOutput': [
              for (var line = 0; line < lines; line++) 'é "line" $line\n',
            ].join(),
          },
        },
      };

      Future<
        ({
          MonkeyMuxAcpTransport transport,
          List<AcpDecodedFrame> received,
          List<MonkeyMuxAcpTransportStatus> states,
          void Function(String wire) send,
          Future<void> Function() drop,
          List<Map<String, Object?>> Function() written,
          RecordingDiagnosticsLogger diagnostics,
        })
      >
      open(int connectionId) async {
        final h = harness(connectionId: connectionId, nextSequence: () => 100);
        final diagnostics = RecordingDiagnosticsLogger();
        final transport =
            MonkeyMuxAcpBridgeService(
              installer: _FakeInstaller(
                const MonkeyMuxInstallation(
                  executablePath: '/bin/monkeymux',
                  platform: 'darwin-arm64',
                  version: 'test',
                ),
              ),
              monkeyMuxService: h.mux,
              diagnostics: diagnostics,
            ).connect(
              sessionProvider: () async => h.session,
              bridgeId: _bridgeId,
              providerId: 'copilot',
              reconnectBackoff: const [Duration(seconds: 30)],
              lastAcknowledgedSequence: 10,
            );
        addTearDown(transport.close);
        final received = <AcpDecodedFrame>[];
        final states = <MonkeyMuxAcpTransportStatus>[];
        final frames = transport.incomingFrames.listen(received.add);
        final changes = transport.states.listen(
          (state) => states.add(state.status),
        );
        addTearDown(frames.cancel);
        addTearDown(changes.cancel);
        await _waitUntil(() => transport.isConnected);
        return (
          transport: transport,
          received: received,
          states: states,
          send: (String wire) => h.controls.last.addText(
            _frame({
              'type': 'acp_stream_data',
              'stream': framesOfType(
                h.streamFrames,
                'acp_stream_open',
              ).last['stream'],
              'data': wire,
              'bytes': utf8.encode(wire).length,
            }),
          ),
          drop: () => h.controls.last.remoteClose(),
          written: () => [
            for (final frame in framesOfType(
              h.streamFrames,
              'acp_stream_write',
            ))
              for (final line in const LineSplitter().convert(
                frame['data']! as String,
              ))
                _decodeFrame(utf8.encode(line)),
          ],
          diagnostics: diagnostics,
        );
      }

      List<Object?> hellos(List<Map<String, Object?>> written) => [
        for (final message in written)
          if (message['type'] == 'hello')
            (
              message['lastAck'],
              (message['capabilities']! as List).contains(
                monkeyMuxAcpCardDeltasCapability,
              ),
            ),
      ];

      test('arrive as they do for a client that does not ask', () async {
        final asked = await open(1840);
        final plain = await open(1841);
        final bridge = _CardSender();
        final wire = StringBuffer();
        var whole = 0;
        for (var sequence = 11; sequence <= 30; sequence++) {
          final frame = _historyOutput(sequence, card(sequence * 9));
          whole += frame.length;
          plain.send(frame);
          wire.write(bridge.send(sequence, card(sequence * 9)));
        }
        // Each line cut in two, and held back in the middle.
        final lines = '$wire';
        expect(lines.length, lessThan(whole ~/ 4));
        for (var at = 0; at < lines.length; at += 997) {
          asked.send(lines.substring(at, math.min(at + 997, lines.length)));
          await pumpEventQueue();
        }
        await _waitUntil(
          () => asked.received.length == 20 && plain.received.length == 20,
        );
        for (final (index, frame) in asked.received.indexed) {
          expect(frame.message, plain.received[index].message);
          // Limits on what a chat holds count the whole card.
          expect(frame.byteLength, plain.received[index].byteLength);
          expect(frame.isReplay, plain.received[index].isReplay);
        }
        expect(asked.transport.lastDeliveredSequence, 30);
        expect(hellos(asked.written()), [(10, true)]);
      });

      test('are sent whole again after one that does not fit', () async {
        final h = await open(1842);
        final bridge = _CardSender();
        h.send(bridge.send(11, card(20)) + bridge.send(12, card(21)));
        await _waitUntil(() => h.received.length == 2);
        bridge.lose(0);
        h.send(bridge.send(13, card(22)) + bridge.send(14, card(23)));
        await _waitUntil(() => h.states.length >= 3);
        await h.transport.write(
          utf8.encode(
            '{"jsonrpc":"2.0","id":1,"method":"session/prompt",'
            '"params":{"sessionId":"session-1","prompt":[]}}\n',
          ),
        );
        // At once, whatever a lost channel would have waited for.
        await _waitUntil(() => h.transport.isConnected);
        expect(hellos(h.written()), [(10, true), (12, false)]);
        h.send(_historyOutput(13, card(22)) + _historyOutput(14, card(23)));
        await _waitUntil(() => h.received.length == 4);
        expect(
          [for (final frame in h.received) frame.message],
          [card(20), card(21), card(22), card(23)],
        );
        expect(h.states.skip(1), [
          MonkeyMuxAcpTransportStatus.connected,
          MonkeyMuxAcpTransportStatus.reconnecting,
          MonkeyMuxAcpTransportStatus.connected,
        ]);
        expect(
          h.written().where((message) => message['type'] == 'input'),
          hasLength(1),
        );
        final refused = h.diagnostics.events.singleWhere(
          (event) => event.message == 'card_delta_refused',
        );
        expect(refused.fields, containsPair('sequence', 12));
        expect(refused.fields, containsPair('restoredCount', 1));
        expect(refused.searchableText, isNot(contains('line')));
      });

      test('do not build on a line that a lost channel cut off', () async {
        final h = await open(1843);
        final old = _CardSender();
        h.send(
          old.send(11, card(20)) +
              old.send(12, card(22), slot: 1).substring(0, 400),
        );
        await _waitUntil(() => h.received.length == 1);
        await pumpEventQueue();
        await h.drop();
        await _waitUntil(() => !h.transport.isConnected);
        h.transport.reconnectNow(resetAttempts: true);
        await _waitUntil(() => h.transport.isConnected);
        expect(hellos(h.written()), [(10, true), (11, true)]);
        final bridge = _CardSender();
        h.send(
          bridge.send(12, card(22)) +
              bridge.send(13, card(23)) +
              bridge.send(14, card(24), slot: 1) +
              bridge.send(15, card(25), slot: 1),
        );
        await _waitUntil(() => h.received.length == 5);
        expect(
          [for (final frame in h.received) frame.message],
          [card(20), card(22), card(23), card(24), card(25)],
        );
        expect(hellos(h.written()), hasLength(2));
      });

      test('are not looked for once one was refused', () async {
        final h = await open(1845);
        final lookalike = _CardSender.lookalike(11, card(20));
        h.send(lookalike);
        await _waitUntil(() => hellos(h.written()).length == 2);
        await _waitUntil(() => h.transport.isConnected);
        h.send(lookalike + _CardSender.lookalike(12, card(21)));
        await _waitUntil(() => h.received.length == 2);
        expect(h.received.first.message, card(20));
        await h.drop();
        await _waitUntil(() => !h.transport.isConnected);
        h.transport.reconnectNow(resetAttempts: true);
        await _waitUntil(() => h.transport.isConnected);
        h.send(_CardSender.lookalike(13, card(22)));
        await _waitUntil(() => h.received.length == 3);
        expect(hellos(h.written()), [(10, true), (10, false), (12, false)]);
      });

      test('do not build on a card of an earlier channel', () async {
        final h = await open(1844);
        final old = _CardSender();
        h.send(old.send(11, card(20)));
        await _waitUntil(() => h.received.length == 1);
        await h.drop();
        await _waitUntil(() => !h.transport.isConnected);
        h.transport.reconnectNow(resetAttempts: true);
        await _waitUntil(() => h.transport.isConnected);
        h.send(old.send(12, card(21)));
        await _waitUntil(() => hellos(h.written()).length == 3);
        expect(hellos(h.written()).last, (11, false));
        expect(h.received, hasLength(1));
      });
    });

    test(
      'keeps the channel for a chat, then releases it when the chat closes',
      () async {
        final h = harness(connectionId: 1804);
        final windows = h.mux
            .watchWindowChanges(h.session, 'work')
            .listen((_) {});
        await _waitUntil(() => h.controls.isNotEmpty);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        await _waitUntil(() => transport.isConnected);

        // The window list's last listener leaves while the chat is attached.
        await windows.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(h.controls.single.localCloseCount, 0);
        expect(transport.isConnected, isTrue);

        await transport.close();
        await _waitUntil(() => h.controls.single.localCloseCount == 1);
        expect(h.controls, hasLength(1));
      },
    );

    test(
      'leaves an outgoing helper for the one that took over the socket',
      () async {
        // The channel opened before an upgrade still reaches the old helper,
        // which stays alive to host native bridges.
        final h = harness(
          connectionId: 1806,
          installedVersion: '0.1.271',
          servers: [
            (version: '0.1.270', relay: false),
            (version: '0.1.271', relay: true),
          ],
        );
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
        );
        addTearDown(transport.close);
        await _waitUntil(() => transport.isConnected);

        expect(h.controls, hasLength(2));
        expect(h.controls.first.localCloseCount, 1);
        expect(h.sshAttaches, isEmpty);
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), hasLength(1));
      },
    );

    test(
      'reconnects once to an older server, then attaches over SSH',
      () async {
        final h = harness(
          connectionId: 1807,
          installedVersion: '0.1.271',
          servers: [(version: '0.1.270', relay: false)],
        );
        for (var attach = 1; attach <= 2; attach++) {
          final transport = h.bridge.connect(
            sessionProvider: () async => h.session,
            bridgeId: _bridgeId,
            providerId: 'copilot',
          );
          addTearDown(transport.close);
          await _waitUntil(() => transport.isConnected);
          expect(h.sshAttaches, hasLength(attach));
        }
        // The declined update is not retried on the second attach.
        expect(h.controls, hasLength(2));
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), isEmpty);
      },
    );

    test('falls back to an SSH attach on a server without the relay', () async {
      final h = harness(relay: false, connectionId: 1803);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
      );
      addTearDown(transport.close);
      await _waitUntil(() => transport.isConnected);

      expect(h.sshAttaches, hasLength(1));
      expect(h.commands.last, contains("'connect'"));
      expect(framesOfType(h.streamFrames, 'acp_stream_open'), isEmpty);
    });

    test('wakes a reconnecting transport immediately when controlChannelReady '
        'fires after recovery', () async {
      final h = harness(connectionId: 1815);
      final transport = h.bridge.connect(
        sessionProvider: () async => h.session,
        bridgeId: _bridgeId,
        providerId: 'copilot',
        // Long backoff so waking only happens via controlChannelReady.
        reconnectBackoff: const [Duration(seconds: 30)],
      );
      addTearDown(transport.close);
      await _waitUntil(() => transport.isConnected);
      expect(h.controls, hasLength(1));

      // Drop the control channel; the transport enters its 30s backoff.
      await h.controls.single.remoteClose();
      await _waitUntil(() => !transport.isConnected);

      // Another consumer brings the control channel back up and completes
      // hello (emitting controlChannelReady). The transport should wake
      // without waiting out the 30s backoff timer.
      final windows = h.mux
          .watchWindowChanges(h.session, 'work')
          .listen((_) {});
      addTearDown(windows.cancel);
      await _waitUntil(() => transport.isConnected);
      expect(h.controls, hasLength(2));
    });

    test(
      'ignores controlChannelReady events from unrelated workspaces',
      () async {
        final h = harness(connectionId: 1816);
        final transport = h.bridge.connect(
          sessionProvider: () async => h.session,
          bridgeId: _bridgeId,
          providerId: 'copilot',
          reconnectBackoff: const [Duration(seconds: 30)],
        );
        addTearDown(transport.close);
        await _waitUntil(() => transport.isConnected);
        expect(h.controls, hasLength(1));

        // Drop the control channel for workspace "work"; transport enters its
        // 30s backoff.
        await h.controls.single.remoteClose();
        await _waitUntil(() => !transport.isConnected);

        // Bringing up a control channel for a different workspace on the same
        // host must NOT wake this transport or spend its retry budget.
        final otherWorkspace = h.mux
            .watchWindowChanges(h.session, 'other-workspace')
            .listen((_) {});
        addTearDown(otherWorkspace.cancel);
        await _waitUntil(() => h.controls.length == 2);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(transport.isConnected, isFalse);
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), hasLength(1));

        // Bringing up the matching workspace wakes it immediately.
        final matchingWorkspace = h.mux
            .watchWindowChanges(h.session, 'work')
            .listen((_) {});
        addTearDown(matchingWorkspace.cancel);
        await _waitUntil(() => transport.isConnected);
        expect(framesOfType(h.streamFrames, 'acp_stream_open'), hasLength(2));
      },
    );
  });

  group('stop with waitForExit', () {
    test('a host with no bridge running lists none', () async {
      Future<List<MonkeyMuxAcpBridgeMetadata>> list(
        Map<String, Object?> frame,
      ) {
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = _TestChannel();
              when(() => channel.session.exitCode).thenReturn(0);
              scheduleMicrotask(() async {
                channel.addText(_frame(frame));
                await channel.remoteClose();
              });
              return channel.session;
            });
        return _bridgeService().list(_sshSession(client));
      }

      // The helper leaves `bridges` out when there is none, as it does any
      // empty field. A session whose agent died with its bridge is started
      // again only if that reads as an empty list.
      expect(await list({'version': 1, 'type': 'list'}), isEmpty);
      expect(
        await list({'version': 1, 'type': 'list', 'bridges': <Object?>[]}),
        isEmpty,
      );
      expect(
        await list({
          'version': 1,
          'type': 'list',
          'bridges': [_metadata()],
        }),
        hasLength(1),
      );
      // Anything but a list is still no answer.
      await expectLater(
        list({'version': 1, 'type': 'list', 'bridges': 'none'}),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (error) => error.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.invalidMetadata,
          ),
        ),
      );
    });

    test('stops a bridge only if no client is attached to it, and says '
        'which it was', () async {
      for (final (answer, stopping) in [
        ('stopping', true),
        ('in_use', false),
      ]) {
        final commands = <String>[];
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.first as String);
              final channel = _TestChannel();
              when(() => channel.session.exitCode).thenReturn(0);
              scheduleMicrotask(() async {
                channel.addText(
                  _frame({'version': 1, 'type': answer, 'bridgeId': _bridgeId}),
                );
                await channel.remoteClose();
              });
              return channel.session;
            });

        expect(
          await _bridgeService().stopIfUnattached(
            _sshSession(client),
            _bridgeId,
          ),
          stopping,
        );
        expect(decodeMonkeyMuxLoginShellSafeCommand(commands.single), [
          '/helper',
          'acp',
          'stop',
          '--unattached',
          _bridgeId,
        ]);
      }

      // An answer about another bridge, or one that is neither, is no
      // answer.
      for (final frame in [
        {'version': 1, 'type': 'in_use', 'bridgeId': 'f' * 32},
        {'version': 1, 'type': 'stopped', 'bridgeId': _bridgeId},
      ]) {
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              final channel = _TestChannel();
              when(() => channel.session.exitCode).thenReturn(0);
              scheduleMicrotask(() async {
                channel.addText(_frame(frame));
                await channel.remoteClose();
              });
              return channel.session;
            });
        await expectLater(
          _bridgeService().stopIfUnattached(_sshSession(client), _bridgeId),
          throwsA(isA<MonkeyMuxAcpBridgeException>()),
        );
      }
    });

    test('waited stop can be vetoed during helper setup', () async {
      final client = MockSshClient();
      var changed = false;
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/helper',
            platform: 'linux-amd64',
            version: 'test',
          ),
          onEnsureInstalled: (_) async {
            changed = true;
          },
        ),
      );
      await expectLater(
        service.stop(
          _sshSession(client),
          _bridgeId,
          waitForExit: true,
          cancelled: () => changed,
        ),
        throwsA(isA<MonkeyMuxAcpBridgeException>()),
      );
      expect(changed, isTrue);
      verifyNever(
        () => client.execute(
          any(),
          pty: any(named: 'pty'),
          cancelled: any(named: 'cancelled'),
        ),
      );
    });

    test('runs acp stop --wait and verifies stopped response', () async {
      final commands = <String>[];
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) async {
        commands.add(invocation.positionalArguments.first as String);
        final channel = _TestChannel();
        when(() => channel.session.exitCode).thenReturn(0);
        scheduleMicrotask(() async {
          channel.addText(
            _frame({'version': 1, 'type': 'stopped', 'bridgeId': _bridgeId}),
          );
          await channel.remoteClose();
        });
        return channel.session;
      });
      final service = _bridgeService();

      await service.stop(_sshSession(client), _bridgeId, waitForExit: true);

      expect(commands, hasLength(1));
      expect(decodeMonkeyMuxLoginShellSafeCommand(commands.single), [
        '/helper',
        'acp',
        'stop',
        '--wait',
        _bridgeId,
      ]);
    });

    test(
      'maps acp stop --wait timeout stderr to stopTimeout without falling back',
      () async {
        final commands = <String>[];
        final client = MockSshClient();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              commands.add(invocation.positionalArguments.first as String);
              final channel = _TestChannel();
              when(() => channel.session.exitCode).thenReturn(1);
              scheduleMicrotask(() async {
                channel.stderr.add(
                  Uint8List.fromList(
                    utf8.encode('monkeymux: ACP bridge did not stop\n'),
                  ),
                );
                await channel.remoteClose();
              });
              return channel.session;
            });
        final service = _bridgeService();

        await expectLater(
          service.stop(_sshSession(client), _bridgeId, waitForExit: true),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (e) => e.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.stopTimeout,
            ),
          ),
        );
        expect(commands, hasLength(1));
      },
    );

    test('does not fall back to plain stop when acp stop --wait fails with non-usage error', () async {
      final commands = <String>[];
      final client = MockSshClient();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            commands.add(invocation.positionalArguments.first as String);
            final channel = _TestChannel();
            when(() => channel.session.exitCode).thenReturn(1);
            scheduleMicrotask(() async {
              channel.stderr.add(
                Uint8List.fromList(
                  utf8.encode('monkeymux: unable to stop ACP bridge\n'),
                ),
              );
              await channel.remoteClose();
            });
            return channel.session;
          });
      final service = _bridgeService();

      await expectLater(
        service.stop(_sshSession(client), _bridgeId, waitForExit: true),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
          ),
        ),
      );
      expect(commands, hasLength(1));
    });

    test('maps timed out workspace runClientCommand to stopTimeout', () async {
      final client = MockSshClient();
      final mux = _MockMonkeyMuxService();
      final session = _sshSession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      when(
        () => mux.runClientCommand(
          session,
          'work',
          any(),
          priority: any(named: 'priority'),
        ),
      ).thenAnswer(
        (_) async =>
            const TerminalClientCommandResult(output: '', timedOut: true),
      );
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'linux-amd64',
            version: 'test',
          ),
        ),
        monkeyMuxService: mux,
      );

      await expectLater(
        service.stop(session, _bridgeId, waitForExit: true),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          ),
        ),
      );
    });

    test('falls back on older POSIX helper usage error and polls runtime files until gone', () async {
      final commands = <String>[];
      final client = MockSshClient();
      var call = 0;
      when(
        () => client.execute(
          any(),
          pty: any(named: 'pty'),
          cancelled: any(named: 'cancelled'),
        ),
      ).thenAnswer((invocation) async {
        commands.add(invocation.positionalArguments.first as String);
        call += 1;
        final channel = _TestChannel();
        if (call == 1) {
          when(() => channel.session.exitCode).thenReturn(2);
          scheduleMicrotask(() async {
            channel.stderr.add(
              Uint8List.fromList(
                utf8.encode(
                  'usage: monkeymux acp start --provider LABEL --command COMMAND --cwd DIR | stop <bridge-id> | gc\n',
                ),
              ),
            );
            await channel.remoteClose();
          });
        } else if (call == 2) {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText(
              _frame({'version': 1, 'type': 'stopping', 'bridgeId': _bridgeId}),
            );
            await channel.remoteClose();
          });
        } else if (call == 3) {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText('present\n');
            await channel.remoteClose();
          });
        } else {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText('gone\n');
            await channel.remoteClose();
          });
        }
        return channel.session;
      });
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'linux-amd64',
            version: 'test',
          ),
        ),
        legacyStopWaitTimeout: const Duration(milliseconds: 500),
        legacyStopWaitPollInterval: const Duration(milliseconds: 5),
      );

      await service.stop(_sshSession(client), _bridgeId, waitForExit: true);

      expect(commands, hasLength(4));
      expect(decodeMonkeyMuxLoginShellSafeCommand(commands[0]), [
        '/home/demo/.monkeyssh/monkeymux',
        'acp',
        'stop',
        '--wait',
        _bridgeId,
      ]);
      expect(decodeMonkeyMuxLoginShellSafeCommand(commands[1]), [
        '/home/demo/.monkeyssh/monkeymux',
        'acp',
        'stop',
        _bridgeId,
      ]);
      final probeArgv = decodeMonkeyMuxLoginShellSafeCommand(commands[2]);
      expect(probeArgv.sublist(0, 2), ['/bin/sh', '-c']);
      expect(probeArgv[2], contains(r'monkeymux-acp-$1.sock'));
      expect(probeArgv[2], contains(r'monkeymux-acp-$1.alive'));
      expect(probeArgv.last, _bridgeId);

      // The wait flag was rejected before it stopped anything. A switch
      // during that round trip must veto the second, destructive command.
      call = 0;
      await expectLater(
        service.stop(
          _sshSession(client),
          _bridgeId,
          waitForExit: true,
          cancelled: () => call > 0,
        ),
        throwsA(isA<MonkeyMuxAcpBridgeException>()),
      );
      expect(call, 1);
    });

    test('legacy POSIX fallback throws stopTimeout when runtime files stay present', () async {
      final client = MockSshClient();
      var call = 0;
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        _,
      ) async {
        call += 1;
        final channel = _TestChannel();
        if (call == 1) {
          when(() => channel.session.exitCode).thenReturn(2);
          scheduleMicrotask(() async {
            channel.stderr.add(
              Uint8List.fromList(
                utf8.encode(
                  'usage: monkeymux acp start ... | stop <bridge-id> | gc\n',
                ),
              ),
            );
            await channel.remoteClose();
          });
        } else if (call == 2) {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText(
              _frame({'version': 1, 'type': 'stopping', 'bridgeId': _bridgeId}),
            );
            await channel.remoteClose();
          });
        } else {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText('present\n');
            await channel.remoteClose();
          });
        }
        return channel.session;
      });
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'linux-amd64',
            version: 'test',
          ),
        ),
        legacyStopWaitTimeout: const Duration(milliseconds: 25),
        legacyStopWaitPollInterval: const Duration(milliseconds: 5),
      );

      await expectLater(
        service.stop(_sshSession(client), _bridgeId, waitForExit: true),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.stopTimeout,
          ),
        ),
      );
      expect(call, greaterThanOrEqualTo(3));
    });

    test('legacy POSIX fallback fails closed when runtime dir probe exits non-zero', () async {
      final client = MockSshClient();
      var call = 0;
      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        _,
      ) async {
        call += 1;
        final channel = _TestChannel();
        if (call == 1) {
          when(() => channel.session.exitCode).thenReturn(2);
          scheduleMicrotask(() async {
            channel.stderr.add(
              Uint8List.fromList(
                utf8.encode(
                  'usage: monkeymux acp start ... | stop <bridge-id> | gc\n',
                ),
              ),
            );
            await channel.remoteClose();
          });
        } else if (call == 2) {
          when(() => channel.session.exitCode).thenReturn(0);
          scheduleMicrotask(() async {
            channel.addText(
              _frame({'version': 1, 'type': 'stopping', 'bridgeId': _bridgeId}),
            );
            await channel.remoteClose();
          });
        } else {
          when(() => channel.session.exitCode).thenReturn(3);
          scheduleMicrotask(channel.remoteClose);
        }
        return channel.session;
      });
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'linux-amd64',
            version: 'test',
          ),
        ),
        legacyStopWaitTimeout: const Duration(milliseconds: 500),
        legacyStopWaitPollInterval: const Duration(milliseconds: 5),
      );

      await expectLater(
        service.stop(_sshSession(client), _bridgeId, waitForExit: true),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (e) => e.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperProcess,
          ),
        ),
      );
      expect(call, 3);
    });

    test('falls back on older Windows helper PowerShell exit 1 usage error and polls Windows runtime files', () async {
      final commands = <String>[];
      final client = MockSshClient();
      final mux = _MockMonkeyMuxService();
      final session = _sshSession(client, windows: true)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      var call = 0;
      when(
        () => mux.runClientCommand(
          session,
          'work',
          any(),
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((invocation) async {
        commands.add(invocation.positionalArguments[2] as String);
        call += 1;
        if (call == 1) {
          return const TerminalClientCommandResult(
            output: 'monkeymux.exe : usage: monkeymux acp start ... | stop <bridge-id> | gc\n',
            exitCode: 1,
          );
        }
        if (call == 2) {
          return TerminalClientCommandResult(
            output: _frame({
              'version': 1,
              'type': 'stopping',
              'bridgeId': _bridgeId,
            }),
            exitCode: 0,
          );
        }
        if (call == 3) {
          return const TerminalClientCommandResult(
            output: 'present\r\n',
            exitCode: 0,
          );
        }
        return const TerminalClientCommandResult(
          output: 'gone\r\n',
          exitCode: 0,
        );
      });
      final service = MonkeyMuxAcpBridgeService(
        installer: _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: r'C:\Users\demo\.monkeyssh\monkeymux.exe',
            platform: 'windows-amd64',
            version: 'test',
          ),
        ),
        monkeyMuxService: mux,
        legacyStopWaitTimeout: const Duration(milliseconds: 500),
        legacyStopWaitPollInterval: const Duration(milliseconds: 5),
      );

      await service.stop(session, _bridgeId, waitForExit: true);

      expect(commands, hasLength(4));
      expect(
        decodeEncodedPowerShell(commands[0]),
        contains("\$__flAcpArgs=@('acp','stop','--wait','$_bridgeId')"),
      );
      expect(
        decodeEncodedPowerShell(commands[1]),
        contains("\$__flAcpArgs=@('acp','stop','$_bridgeId')"),
      );
      final probeScript = decodeEncodedPowerShell(commands[2]);
      expect(probeScript, contains('monkeymux-acp-$_bridgeId.sock'));
      expect(probeScript, contains('monkeymux-acp-$_bridgeId.alive'));
      expect(
        probeScript,
        contains(r'Get-ChildItem -LiteralPath $d -Force -Name'),
      );
    });
  });

  group('start with replaceBridgeId', () {
    test(
      'rejects replaceBridgeId when no active MonkeyMux workspace is attached',
      () async {
        final client = MockSshClient();
        final detachedSession = _sshSession(client)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = null;
        final attachedSession = _sshSession(client)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'work';
        final mux = _MockMonkeyMuxService();
        final installer = _FakeInstaller(
          const MonkeyMuxInstallation(
            executablePath: '/home/demo/.monkeyssh/monkeymux',
            platform: 'darwin-arm64',
            version: 'test',
          ),
        );
        final withMux = MonkeyMuxAcpBridgeService(
          installer: installer,
          monkeyMuxService: mux,
        );
        final withoutMux = MonkeyMuxAcpBridgeService(installer: installer);

        await expectLater(
          withMux.start(
            session: detachedSession,
            providerId: 'builtin:opencode',
            providerLabel: 'OpenCode',
            launchArgv: const ['opencode', 'acp'],
            cwd: '/home/demo/project',
            replaceBridgeId: _bridgeId,
          ),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (error) => error.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
            ),
          ),
        );
        await expectLater(
          withoutMux.start(
            session: attachedSession,
            providerId: 'builtin:opencode',
            providerLabel: 'OpenCode',
            launchArgv: const ['opencode', 'acp'],
            cwd: '/home/demo/project',
            replaceBridgeId: _bridgeId,
          ),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (error) => error.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
            ),
          ),
        );

        expect(installer.ensureCount, 0);
        verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
        verifyZeroInteractions(mux);
      },
    );

    test('rejects replaceBridgeId when workspace detaches while ensureInstalled awaits', () async {
      final client = MockSshClient();
      final session = _sshSession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final mux = _MockMonkeyMuxService();
      final installer = _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/home/demo/.monkeyssh/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
        onEnsureInstalled: (currentSession) async {
          currentSession.remoteMuxSessionName = null;
        },
      );
      final service = MonkeyMuxAcpBridgeService(
        installer: installer,
        monkeyMuxService: mux,
      );

      await expectLater(
        service.start(
          session: session,
          providerId: 'builtin:opencode',
          providerLabel: 'OpenCode',
          launchArgv: const ['opencode', 'acp'],
          cwd: '/home/demo/project',
          replaceBridgeId: _bridgeId,
        ),
        throwsA(
          isA<MonkeyMuxAcpBridgeException>().having(
            (error) => error.kind,
            'kind',
            MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          ),
        ),
      );

      expect(installer.ensureCount, 1);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      verifyZeroInteractions(mux);
    });

    test('rejects empty or invalid replaceBridgeId', () async {
      final client = MockSshClient();
      final session = _sshSession(client)
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      final mux = _MockMonkeyMuxService();
      final installer = _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/home/demo/.monkeyssh/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
      );
      final service = MonkeyMuxAcpBridgeService(
        installer: installer,
        monkeyMuxService: mux,
      );

      for (final invalidId in const ['', '   ', 'not-a-bridge-id']) {
        await expectLater(
          service.start(
            session: session,
            providerId: 'builtin:opencode',
            providerLabel: 'OpenCode',
            launchArgv: const ['opencode', 'acp'],
            cwd: '/home/demo/project',
            replaceBridgeId: invalidId,
          ),
          throwsA(
            isA<MonkeyMuxAcpBridgeException>().having(
              (error) => error.kind,
              'kind',
              MonkeyMuxAcpBridgeErrorKind.invalidBridgeId,
            ),
          ),
        );
      }

      expect(installer.ensureCount, 0);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      verifyZeroInteractions(mux);
    });

    test('startAcpBridge with replaceBridgeId verifies window-restart-v1 and workspace attachment on the live channel', () async {
      final installer = _FakeInstaller(
        const MonkeyMuxInstallation(
          executablePath: '/bin/monkeymux',
          platform: 'darwin-arm64',
          version: 'test',
        ),
      );
      final mux = MonkeyMuxService(installer: installer);
      final bridge = MonkeyMuxAcpBridgeService(
        installer: installer,
        monkeyMuxService: mux,
      );

      Future<void> runScenario({
        required int connectionId,
        required List<String> capabilities,
        required bool detachDuringPing,
        required Future<void> Function(
          Future<MonkeyMuxAcpBridgeStartResult> call,
          List<Map<String, Object?>> requests,
        )
        verifyOutcome,
        bool enabledAtPing = false,
        bool streamError = false,
      }) async {
        final client = MockSshClient();
        final session = _sshSession(client, connectionId: connectionId)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'work';
        final requests = <Map<String, Object?>>[];
        var enabled = !enabledAtPing;
        HostAgentFeatures features() =>
            HostAgentFeatures(agentOrchestrator: enabled);
        final ssh = MockSshService();
        when(() => ssh.getSessionsForHost(session.hostId))
            .thenReturn([session]);
        final coordinator = HostOrchestratorPolicyCoordinator(
          sshService: ssh,
          monkeyMux: mux,
          readHostFeatures: (_) async => features(),
          initialFeatures: {session.hostId: features()},
        );
        addTearDown(coordinator.dispose);
        final connector = MonkeyMuxAcpBridgeConnector(
          sessionResolver: (_) async => session,
          monkeyMux: mux,
          bridgeService: bridge,
          orchestratorPolicyCoordinator: coordinator,
        );
        late final _TestChannel control;
        control = _TestChannel(
          onWrite: (line) {
            final request = jsonDecode(line) as Map<String, Object?>;
            requests.add(request);
            if (request['type'] == 'ping') {
              // The setting changes while the control channel is opening.
              if (capabilities.contains(monkeyMuxOrchestratorMcpCapability)) {
                enabled = enabledAtPing;
                coordinator.handleFeaturesUpdate(
                  null,
                  streamError
                      ? AsyncError(StateError('unavailable'), StackTrace.empty)
                      : AsyncData({session.hostId: features()}),
                );
              }
              if (detachDuringPing) {
                session.remoteMuxSessionName = null;
              }
              control
                ..addText(
                  _frame({
                    'type': 'hello',
                    'version': 'test',
                    'serverId': 'srv-$connectionId',
                    'capabilities': capabilities,
                  }),
                )
                ..addText(
                  _frame({'id': request['id'], 'type': 'pong', 'status': 'ok'}),
                );
              return;
            }
            if (request['type'] == 'set_orchestrator_mcp') {
              control.addText(
                _frame({
                  'id': request['id'],
                  'type': 'orchestrator_mcp_updated',
                  'status': 'ok',
                }),
              );
              return;
            }
            if (request['type'] == 'start_acp_bridge') {
              control.addText(
                _frame({
                  'id': request['id'],
                  'type': 'command_output',
                  'status': 'ok',
                  'data': _frame({
                    'version': 1,
                    'type': 'started',
                    'bridgeId': _otherBridgeId,
                    'windowId': '@7',
                  }),
                }),
              );
            }
          },
        );
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => control.session);
        addTearDown(() => mux.clearCache(connectionId));

        await verifyOutcome(
          connector.replaceBridge(
            hostId: session.hostId,
            providerId: AcpBuiltinProviderIds.codex,
            providerLabel: 'Codex',
            launchArgv: const ['codex-acp'],
            cwd: '/home/demo/project',
            refreshExecutable: false,
            replaceBridgeId: _bridgeId,
            resumeSessionId: 'session-1',
          ),
          requests,
        );
        await control.remoteClose();
      }

      await runScenario(
        connectionId: 1711,
        capabilities: const ['run-command-options-v1'],
        detachDuringPing: false,
        verifyOutcome: (call, requests) async {
          await expectLater(
            call,
            throwsA(
              isA<MonkeyMuxAcpBridgeException>().having(
                (error) => error.kind,
                'kind',
                MonkeyMuxAcpBridgeErrorKind.unsupportedVersion,
              ),
            ),
          );
          expect(
            requests.where((r) => r['type'] == 'start_acp_bridge'),
            isEmpty,
          );
        },
      );

      await runScenario(
        connectionId: 1712,
        capabilities: const [monkeyMuxWindowRestartCapability],
        detachDuringPing: true,
        verifyOutcome: (call, requests) async {
          await expectLater(
            call,
            throwsA(
              isA<MonkeyMuxAcpBridgeException>().having(
                (error) => error.kind,
                'kind',
                MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
              ),
            ),
          );
          expect(
            requests.where((r) => r['type'] == 'start_acp_bridge'),
            isEmpty,
          );
        },
      );

      for (final (enabled, unverified, id) in [
        (false, false, 1713),
        (true, false, 1715),
        (false, true, 1716),
      ]) {
        await runScenario(
          connectionId: id,
          enabledAtPing: enabled,
          streamError: unverified,
          capabilities: const [
            monkeyMuxWindowRestartCapability,
            monkeyMuxOrchestratorMcpCapability,
          ],
          detachDuringPing: false,
          verifyOutcome: (call, requests) async {
            final result = await call;
            expect(result.bridgeId, _otherBridgeId);
            expect(result.windowId, '@7');
            final startRequest = requests.singleWhere(
              (r) => r['type'] == 'start_acp_bridge',
            );
            expect(startRequest['replaceBridgeId'], _bridgeId);
            expect(startRequest['resumeSessionId'], 'session-1');
            expect(requests.map((request) => request['type']), [
              'ping',
              'set_orchestrator_mcp',
              'start_acp_bridge',
            ]);
            expect(requests[1]['orchestratorMcp'], enabled);
            expect(startRequest['orchestratorMcp'], enabled);
            for (final request in [requests[1], startRequest]) {
              expect(
                request['orchestratorMcpUnverified'],
                unverified ? isTrue : isNull,
              );
            }
          },
        );
      }
    });

    test(
      'promoteWindow builds Windows provider command on Windows hosts',
      () async {
        final client = MockSshClient();
        final session = _sshSession(client, connectionId: 1714, windows: true)
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'main';
        final monkeyMux = _MockMonkeyMuxService();
        String? capturedCommand;
        String? capturedCwd;
        when(
          () => monkeyMux.promoteWindowToAcp(
            session,
            'main',
            windowId: '@3',
            providerId: AcpBuiltinProviderIds.claudeAgent,
            nativeAcpDefaultStore: true,
            provider: 'Claude Code',
            command: any(named: 'command'),
            cwd: any(named: 'cwd'),
            orchestratorMcp: any(named: 'orchestratorMcp'),
          ),
        ).thenAnswer((invocation) async {
          capturedCommand = invocation.namedArguments[#command] as String;
          capturedCwd = invocation.namedArguments[#cwd] as String?;
          return const MonkeyMuxWindowPromoteResult(
            bridgeId: _otherBridgeId,
            windowId: '@3',
            agentTool: 'claude',
            agentSessionId: '11111111-1111-4111-8111-111111111111',
          );
        });
        final service = MonkeyMuxAcpBridgeService(
          installer: _FakeInstaller(
            const MonkeyMuxInstallation(
              executablePath: r'C:\Users\demo\.monkeymux\bin\monkeymux.exe',
              platform: 'windows-amd64',
              version: 'test',
            ),
          ),
          monkeyMuxService: monkeyMux,
        );

        final result = await service.promoteWindow(
          session: session,
          windowId: '@3',
          providerId: AcpBuiltinProviderIds.claudeAgent,
          providerLabel: 'Claude Code',
          launchArgv: const ['claude-agent-acp'],
          cwd: r'C:\Users\demo\repo',
        );

        expect(result.bridgeId, _otherBridgeId);
        expect(result.windowId, '@3');
        expect(capturedCwd, r'C:\Users\demo\repo');
        expect(
          capturedCommand,
          buildMonkeyMuxAcpProviderCommand(
            const ['claude-agent-acp'],
            isWindows: true,
            providerId: AcpBuiltinProviderIds.claudeAgent,
          ),
        );
        expect(capturedCommand, startsWith('powershell '));
        expect(capturedCommand, contains('-EncodedCommand '));
      },
    );
  });
}
