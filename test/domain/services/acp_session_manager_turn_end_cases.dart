// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_json.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_activity.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_writer_lease.dart';
import 'package:monkeyssh/domain/models/connection_attention.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_lifecycle_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';
import 'package:monkeyssh/presentation/controllers/acp_turn_recovery.dart';

import '../../helpers/acp_test_fakes.dart';

Future<void> _pump() => pumpAcpEventLoop();

const _endTurn = {'stopReason': 'end_turn'};

/// The first session update came from a saved bridge frame, the rest are live.
class _ReplayedPrefix extends _BreakingLink {
  _ReplayedPrefix({super.onRequest});

  bool _replayed = false;
  @override
  Stream<AcpDecodedFrame> get incomingFrames => incoming.map((bytes) {
    final message = AcpJson.immutableObject(
      (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>(),
    );
    final prefix = !_replayed && message['method'] == 'session/update';
    if (prefix) _replayed = true;
    return AcpDecodedFrame(
      message: message,
      byteLength: bytes.length,
      isReplay: prefix,
    );
  });
}

/// Counts the turns that are announced as finished.
class _Notices extends LocalNotificationService {
  int finished = 0;

  @override
  Future<void> showAcpNotification({
    required int notificationId,
    required String title,
    required String body,
    required AcpNotificationPayload payload,
    String? subtitle,
    List<String> requestIds = const [],
  }) async {
    if (payload.kind == AcpNotificationKind.completion) finished++;
  }
}

/// A link that can break under a request.
class _BreakingLink extends FakeAcpTransport
    implements AcpResendingTransport, AcpDecodedTransport {
  _BreakingLink({super.onRequest});

  @override
  late AcpOpenRequests openRequests;

  /// Whether what arrives now is what the chat missed.
  bool replays = false;

  @override
  Stream<AcpDecodedFrame> get incomingFrames => incoming.map((bytes) {
    final message = AcpJson.immutableObject(
      (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>(),
    );
    return AcpDecodedFrame(
      message: message,
      byteLength: bytes.length,
      isReplay: replays && message['method'] == 'session/update',
    );
  });
}

/// A connector whose status answers can be held back, as by a slow network.
class _Connector extends FakeAcpBridgeConnector {
  _Connector({
    super.metadataBuilder,
    super.transportFactory,
    super.promptDeliveryByRequestId,
  });

  Completer<void>? answerGate;
  bool shareStatus = false;
  Future<MonkeyMuxAcpBridgeMetadata>? shared;

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(int hostId, String bridgeId) {
    Future<MonkeyMuxAcpBridgeMetadata> read() async {
      final gate = answerGate;
      final answer = await super.bridgeStatus(hostId, bridgeId);
      await gate?.future;
      return answer;
    }

    if (!shareStatus) return read();
    return shared ??= read().whenComplete(() {
      shared = null;
    });
  }
}

/// Registers tests for how a chat learns that a turn it did not start ended.
void registerDomainServicesAcpSessionManagerTurnEndTests() {
  group('acp_session_manager_turn_end', () {
    late AppDatabase database;
    late _Connector connector;
    late AcpSessionManager manager;
    late List<Object> promptIds;
    // Those of the input for a running turn, which the agent takes if set.
    List<Object>? steerIds;
    var turnsInFlight = 0;
    var statusReadsFail = false;
    // The sessions that the bridge says work on a prompt.
    Set<String>? prompted;
    var protocolVersion = 1;
    var replayPrefix = false;
    // Whether the agent had the last prompt when the connection was lost.
    var delivery = AcpInputDelivery.unknown;
    // Runs during the setup of a connection, once the chat listens to it.
    void Function(FakeAcpTransport wire)? duringSetup;
    // Runs as the agent is asked for the conversation.
    void Function(FakeAcpTransport wire)? onLoad;

    // The default is a poll that never runs in a test, so that only a hint
    // can end the turn.
    void build({Duration poll = const Duration(hours: 1)}) {
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: poll,
      );
      addTearDown(manager.dispose);
    }

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      turnsInFlight = 0;
      statusReadsFail = false;
      prompted = null;
      protocolVersion = 1;
      replayPrefix = false;
      delivery = AcpInputDelivery.unknown;
      duringSetup = null;
      onLoad = null;
      promptIds = [];
      steerIds = null;
      connector = _Connector(
        promptDeliveryByRequestId: (_, id) =>
            id == promptIds.last ? delivery : AcpInputDelivery.unknown,
        metadataBuilder: (bridgeId) {
          if (statusReadsFail) throw StateError('connection lost');
          return fakeAcpBridgeMetadata(
            bridgeId,
            inFlightTurnCount: turnsInFlight,
            promptedSessionRefs: prompted,
          );
        },
        transportFactory: (_, _, _, {required takeOver}) {
          final make = replayPrefix ? _ReplayedPrefix.new : _BreakingLink.new;
          final wire = make(
            onRequest: (wire, id, method, _) {
              if (method == 'initialize' && protocolVersion == 2) {
                wire.reply(id, const {
                  'protocolVersion': 2,
                  'info': {'name': 'agent', 'version': '1.0.0'},
                  'capabilities': {
                    'session': {'resume': <String, Object?>{}},
                  },
                });
                return true;
              }
              if (steerIds case final ids?) {
                if (method == 'initialize') {
                  wire.reply(id, const {
                    'protocolVersion': 1,
                    'agentCapabilities': {'loadSession': true},
                    '_meta': {
                      'steering': {'supported': true},
                    },
                  });
                  return true;
                }
                if (method == '_session/steering') {
                  ids.add(id);
                  return true;
                }
              }
              if (method == 'session/load') onLoad?.call(wire);
              if (method != 'session/prompt') return false;
              promptIds.add(id);
              return true;
            },
          );
          scheduleMicrotask(() => duringSetup?.call(wire));
          return wire;
        },
      );
      build();
    });

    Future<AcpSessionKey> start({
      String providerId = AcpBuiltinProviderIds.copilotCli,
    }) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: providerId,
        cwd: '/repo',
      );
      await _pump();
      return (result as AcpSessionLaunchStarted).key;
    }

    FakeAcpTransport wireOf(AcpSessionKey key) =>
        connector.transports[key.bridgeId]!;

    AcpPromptStatus statusOf(AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)!.promptStatus;

    /// Fails by timeout when the turn does not end. The poll is an hour away.
    Future<void> untilIdle(AcpSessionKey key) async {
      while (statusOf(key) != AcpPromptStatus.idle) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    List<String> textsOf(AcpSessionKey key) => [
      for (final entry
          in manager.state
              .byKeyValue(key.value)!
              .timeline
              .entries
              .whereType<AcpMessageEntry>())
        entry.content.whereType<AcpTextContent>().map((c) => c.text).join(),
    ];

    /// Another device's turn starts, and the checks are counted from here.
    Future<void> peerTurn(
      AcpSessionKey key, {
      String requestId = 'prompt-phone',
    }) async {
      turnsInFlight = 1;
      connector.statusCount = 0;
      wireOf(key).notify(kAcpPeerPromptMethod, {
        'sessionId': key.acpSessionId,
        'requestId': requestId,
        'prompt': [
          {'type': 'text', 'text': 'from the phone'},
        ],
      });
      await _pump();
      expect(statusOf(key), AcpPromptStatus.streaming);
    }

    Future<void> reattach(AcpSessionKey key) async {
      await manager.detachSession(key);
      await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      await _pump();
    }

    /// The chat opens while a turn runs that it knows nothing of.
    Future<void> joinTurn(AcpSessionKey key) async {
      turnsInFlight = 1;
      await reattach(key);
      expect(statusOf(key), AcpPromptStatus.streaming);
      connector.statusCount = 0;
    }

    void agentSays(AcpSessionKey key, String text) =>
        wireOf(key).notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': text},
          },
        });

    for (final failed in [false, true]) {
      test('the ${failed ? 'error' : 'response'} that ends another '
          "device's turn ends it here, with one check", () async {
        final key = await start();
        await peerTurn(key);
        turnsInFlight = 0;
        // The first shows at once, and the next waits for the update timer.
        agentSays(key, 'the last');
        await Future<void>.delayed(Duration.zero);
        agentSays(key, ' words');
        failed
            ? wireOf(key).replyError('prompt-phone', -32603, 'failed')
            : wireOf(key).reply('prompt-phone', _endTurn);
        // Not a pump: the text shows by the time the chat reads as idle, and
        // not when the update timer next runs.
        for (var i = 0; statusOf(key) != AcpPromptStatus.idle; i++) {
          expect(i, lessThan(100));
          await Future<void>.delayed(Duration.zero);
        }
        expect(textsOf(key), ['from the phone', 'the last words']);
        expect(connector.statusCount, 1);
        await _pump();
        expect(connector.statusCount, 1);
      });
    }

    test('responses that end no turn cause no check', () async {
      final key = await start();
      await peerTurn(key);
      final wire = wireOf(key);
      for (var i = 0; i < 20; i++) {
        wire
          ..reply('mode-$i', const <String, Object?>{})
          ..reply('steer-$i', const {'outcome': 'injected'})
          ..reply('null-$i', null);
      }
      await _pump();
      expect(connector.statusCount, 0);
      expect(statusOf(key), AcpPromptStatus.streaming);
    });

    test('a stream of responses causes few checks', () async {
      final key = await start();
      await joinTurn(key);
      for (var i = 0; i < 100; i++) {
        wireOf(key).reply('other-$i', _endTurn);
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(connector.statusCount, 3);
      expect(statusOf(key), AcpPromptStatus.streaming);
    });

    test('after too many hints the poll finds the end, and the next hints '
        'count again', () async {
      build(poll: const Duration(milliseconds: 300));
      final key = await start();
      await joinTurn(key);
      Future<void> hints() async {
        for (var i = 0; i < 10; i++) {
          wireOf(key).reply('other-$i', _endTurn);
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }

      await hints();
      final before = connector.statusCount;
      expect(before, greaterThanOrEqualTo(3));
      while (connector.statusCount == before) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await hints();
      expect(connector.statusCount, greaterThanOrEqualTo(before + 4));
      turnsInFlight = 0;
      await untilIdle(key);
    }, timeout: const Timeout(Duration(seconds: 20)));

    test('off screen, a turn is checked rarely while the bridge says that it '
        'is a prompt, whose end still shows at once', () async {
      final level = UserEngagementMonitor.instance.level;
      addTearDown(() => level.value = UserEngagement.interacting);
      build(poll: const Duration(milliseconds: 10));
      final key = await start();
      level.value = UserEngagement.away;
      await joinTurn(key);
      while (connector.statusCount < 4) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      prompted = {MonkeyMuxAcpBridgeMetadata.sessionRef(key.acpSessionId)};
      final before = connector.statusCount;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // The one that was due already, and at most one more.
      expect(connector.statusCount, lessThanOrEqualTo(before + 2));
      turnsInFlight = 0;
      wireOf(key).reply('prompt-phone', _endTurn);
      for (var i = 0; statusOf(key) != AcpPromptStatus.idle; i++) {
        expect(i, lessThan(100));
        await Future<void>.delayed(Duration.zero);
      }
    });

    test('responses in one read share a check, and one that comes during a '
        'check is followed by another', () async {
      final key = await start();
      await joinTurn(key);
      final gate = connector.answerGate = Completer<void>();
      final wire = wireOf(key)..reply('other', _endTurn);
      await _pump();
      expect(connector.statusCount, 1);
      // That check saw the turn running. It ends before the answer is here.
      turnsInFlight = 0;
      wire
        ..reply('prompt-phone', _endTurn)
        ..reply('another', _endTurn);
      await _pump();
      expect(connector.statusCount, 1);
      expect(statusOf(key), AcpPromptStatus.streaming);
      connector.answerGate = null;
      gate.complete();
      await untilIdle(key);
      expect(connector.statusCount, 2);
    });

    test('a connection that drops right after the response leaves the end to '
        'the poll', () async {
      build(poll: const Duration(milliseconds: 300));
      final key = await start();
      await joinTurn(key);
      statusReadsFail = true;
      turnsInFlight = 0;
      final gate = connector.answerGate = Completer<void>();
      wireOf(key)
        ..reply('prompt-phone', _endTurn)
        // Also one that comes while the failing check is under way.
        ..reply('another', _endTurn);
      gate.complete();
      await _pump();
      expect(connector.statusCount, 1);
      expect(statusOf(key), AcpPromptStatus.streaming);
      statusReadsFail = false;
      await untilIdle(key);
      expect(connector.statusCount, 2);
    });

    test('a detach during the check drops its answer, and the replaced '
        'connection causes no more', () async {
      final key = await start();
      await joinTurn(key);
      final old = wireOf(key);
      final gate = connector.answerGate = Completer<void>();
      old.reply('other', _endTurn);
      await _pump();
      expect(connector.statusCount, 1);
      connector.answerGate = null;
      await reattach(key);
      expect(identical(wireOf(key), old), isFalse);
      expect(statusOf(key), AcpPromptStatus.streaming);
      connector.statusCount = 0;
      turnsInFlight = 0;
      gate.complete();
      old.reply('prompt-phone', _endTurn);
      await _pump();
      expect(connector.statusCount, 0);
      expect(statusOf(key), AcpPromptStatus.streaming);
      wireOf(key).reply('prompt-phone', _endTurn);
      await untilIdle(key);
    });

    test('a prompt the host sent ends with its own response only', () async {
      final key = await start();
      turnsInFlight = 0;
      connector.statusCount = 0;
      // The bridge announces it just before it counts it.
      wireOf(key)
        ..notify(kAcpHostPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'monkeymux-host-1',
          'prompt': [
            {'type': 'text', 'text': 'from another agent'},
          ],
        })
        ..reply('another-chat', _endTurn);
      await _pump();
      expect(connector.statusCount, 0);
      expect(statusOf(key), AcpPromptStatus.streaming);
      wireOf(key).reply('monkeymux-host-1', _endTurn);
      await untilIdle(key);
      expect(connector.statusCount, 1);
    });

    test('a check that finds the turn over during a reattach is not undone '
        'by it', () async {
      final key = await start();
      turnsInFlight = 1;
      duringSetup = (wire) {
        wire.notify(kAcpPeerPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'prompt-phone',
          'prompt': [
            {'type': 'text', 'text': 'from the phone'},
          ],
        });
        turnsInFlight = 0;
        wire.reply('prompt-phone', _endTurn);
      };
      await reattach(key);
      await untilIdle(key);
    });

    for (final during in ['the turn', 'the reattach']) {
      test("another device's steer during $during does not hide the end of a "
          'turn joined midway', () async {
        final key = await start();
        void steer(FakeAcpTransport wire) => wire
          ..notify(kAcpPeerPromptMethod, {
            'sessionId': key.acpSessionId,
            'requestId': 'steer',
            'prompt': [
              {'type': 'text', 'text': 'steer'},
            ],
          })
          ..reply('steer', const {'outcome': 'injected'});
        if (during == 'the reattach') duringSetup = steer;
        await joinTurn(key);
        if (during == 'the turn') steer(wireOf(key));
        await _pump();
        expect(connector.statusCount, 0);
        turnsInFlight = 0;
        wireOf(key).reply('prompt-unknown', _endTurn);
        await untilIdle(key);
        expect(connector.statusCount, 1);
      });
    }

    test(
      'a new monitor cannot take a shared idle result from an old turn',
      () async {
        final key = await start();
        await peerTurn(key, requestId: 'first');
        connector.shareStatus = true;
        final idle = connector.answerGate = Completer<void>();
        turnsInFlight = 0;
        wireOf(key).reply('first', _endTurn);
        await _pump();
        await peerTurn(key, requestId: 'second');
        await peerTurn(key, requestId: 'steer');
        final waiting = manager.prompt(key, const [
          AcpTextContent('wait for second'),
        ]);
        wireOf(key).replyError('steer', -32603, 'declined');
        await _pump();
        connector.answerGate = null;
        idle.complete();
        await _pump();
        expect(statusOf(key), AcpPromptStatus.streaming);
        expect(promptIds, isEmpty);
        expect(connector.statusCount, 1);
        turnsInFlight = 0;
        wireOf(key).reply('second', _endTurn);
        for (var i = 0; i < 100 && promptIds.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        expect(promptIds, hasLength(1));
        wireOf(key).reply(promptIds.single, _endTurn);
        await waiting;
        await untilIdle(key);
      },
    );

    test('a check that fails after a newer turn began does not lose what was '
        'heard of that turn', () async {
      final key = await start();
      await peerTurn(key, requestId: 'one');
      final older = connector.answerGate = Completer<void>();
      wireOf(key).reply('one', _endTurn);
      await peerTurn(key, requestId: 'two');
      await peerTurn(key, requestId: 'three');
      final newer = connector.answerGate = Completer<void>();
      // This check still finds a turn, and the end comes during it.
      wireOf(key).reply('two', _endTurn);
      expect(connector.statusCount, 0);
      older.completeError(StateError('connection lost'));
      await _pump();
      expect(connector.statusCount, 1);
      turnsInFlight = 0;
      wireOf(key).reply('three', _endTurn);
      connector.answerGate = null;
      newer.complete();
      await untilIdle(key);
      expect(connector.statusCount, 2);
    });

    test('turns that keep starting do not renew the limit on checks', () async {
      final key = await start();
      await peerTurn(key);
      for (var i = 0; i < 10; i++) {
        // A steer that the agent then declines.
        wireOf(key)
          ..notify(kAcpPeerPromptMethod, {
            'sessionId': key.acpSessionId,
            'requestId': 'steer-$i',
            'prompt': [
              {'type': 'text', 'text': 'steer'},
            ],
          })
          ..replyError('steer-$i', -32603, 'declined');
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(connector.statusCount, 3);
      expect(statusOf(key), AcpPromptStatus.streaming);
    });

    test('the limit on checks is per turn', () async {
      final key = await start();
      for (var i = 0; i < 6; i++) {
        await peerTurn(key, requestId: 'prompt-$i');
        turnsInFlight = 0;
        wireOf(key).reply('prompt-$i', _endTurn);
        await untilIdle(key);
        expect(connector.statusCount, 1);
      }
    });

    test('a turn that starts during the check for the last one is not '
        'checked for it', () async {
      final key = await start();
      await joinTurn(key);
      final gate = connector.answerGate = Completer<void>();
      turnsInFlight = 0;
      wireOf(key)
        ..reply('prompt-phone', _endTurn)
        ..reply('other', _endTurn);
      connector.answerGate = null;
      // The answer under way says that nothing runs.
      await peerTurn(key, requestId: 'prompt-2');
      gate.complete();
      await _pump();
      expect(connector.statusCount, 0);
      expect(statusOf(key), AcpPromptStatus.streaming);
    });

    test('a reattach that ends during a check makes another', () async {
      final key = await start();
      turnsInFlight = 1;
      final gate = Completer<void>();
      var hinted = 0;
      duringSetup = (wire) {
        connector.answerGate = gate;
        wire.notify(kAcpPeerPromptMethod, {
          'sessionId': key.acpSessionId,
          'requestId': 'prompt-phone',
          'prompt': [
            {'type': 'text', 'text': 'from the phone'},
          ],
        });
        final before = connector.statusCount;
        turnsInFlight = 0;
        wire.reply('prompt-phone', _endTurn);
        hinted = connector.statusCount - before;
        connector.answerGate = null;
      };
      await reattach(key);
      expect(hinted, 1);
      final reads = connector.statusCount;
      gate.complete();
      await untilIdle(key);
      expect(connector.statusCount, greaterThan(reads));
    });

    test('an ACP v2 agent that reports idle while a reattach sets up ends the '
        'turn', () async {
      protocolVersion = 2;
      final key = await start();
      turnsInFlight = 1;
      duringSetup = (wire) {
        turnsInFlight = 0;
        wire.notify('session/update', {
          'sessionId': key.acpSessionId,
          'update': {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'end_turn',
          },
        });
      };
      await reattach(key);
      await untilIdle(key);
    });

    test("this device's own turn ends with its own response and no check, "
        'whatever else is answered', () async {
      final key = await start();
      connector.statusCount = 0;
      final sent = manager.prompt(key, const [AcpTextContent('mine')]);
      await _pump();
      turnsInFlight = 1;
      wireOf(key).reply('other', _endTurn);
      await _pump();
      expect(statusOf(key), AcpPromptStatus.streaming);
      turnsInFlight = 0;
      wireOf(key).reply(promptIds.single, _endTurn);
      expect((await sent).stopReason, AcpStopReason.endTurn);
      await untilIdle(key);
      expect(connector.statusCount, 0);
      // Nor is it remembered for the next turn.
      await peerTurn(key);
      expect(connector.statusCount, 0);
    });

    // Copilot takes a message during a turn, the other one takes one at a time.
    for (final providerId in [
      AcpBuiltinProviderIds.copilotCli,
      AcpBuiltinProviderIds.claudeAgent,
    ]) {
      group('a message a break in the network took ($providerId)', () {
        late AcpSessionKey key;
        AcpOpenRequests link() => (wireOf(key) as _BreakingLink).openRequests;
        AcpSessionState chat() => manager.state.byKeyValue(key.value)!;

        test('comes back when it never arrived, and is no turn', () async {
          key = await start(providerId: providerId);
          final notices = _Notices();
          final lifecycle = AcpLifecycleService(
            sessionManager: manager,
            hasActiveSshSession: (_) => true,
            notificationService: notices,
            diagnostics: const NoopDiagnosticsLogger(),
          )..start();
          addTearDown(notices.dispose);
          addTearDown(lifecycle.dispose);
          await lifecycle.handleBackground();
          final sent = manager.prompt(key, const [AcpTextContent('one')]);
          final ended = expectLater(
            sent,
            throwsA(isA<AcpPromptNotSentException>()),
          );
          await _pump();
          expect(textsOf(key), ['one']);
          // As Home and the window list have it.
          expect(nativeTurnState(session: chat()), NativeTurnState.running);
          expect(link().maySendAgain(promptIds.single), isTrue);
          link().lost(promptIds.single, maybeDelivered: false);
          await ended;
          await _pump();
          expect(statusOf(key), AcpPromptStatus.idle);
          expect(nativeTurnState(session: chat()), NativeTurnState.idle);
          expect(notices.finished, 0);
          expect(chat().error?.message, contains('before your message'));
          expect(textsOf(key), isEmpty);
          expect(link().maySendAgain(promptIds.single), isFalse);

          final next = manager.prompt(key, const [AcpTextContent('two')]);
          await _pump();
          wireOf(key).reply(promptIds.last, _endTurn);
          expect((await next).stopReason, AcpStopReason.endTurn);
          expect(textsOf(key), ['two']);
          expect(chat().error, isNull);
          await _pump();
          expect(notices.finished, 1);
        });

        test('makes room for the one that waits behind it', () async {
          key = await start(providerId: providerId);
          final ended = expectLater(
            manager.prompt(key, const [AcpTextContent('one')]),
            throwsA(isA<AcpPromptNotSentException>()),
          );
          await _pump();
          final next = manager.prompt(key, const [AcpTextContent('two')]);
          await _pump();
          expect(link().maySendAgain(promptIds.single), isTrue);
          link().lost(promptIds.single, maybeDelivered: false);
          await ended;
          await _pump();
          expect(promptIds, hasLength(2));
          expect(statusOf(key), AcpPromptStatus.streaming);
          wireOf(key).reply(promptIds.last, _endTurn);
          await next;
        });

        test('does not go out once the user stopped it', () async {
          key = await start(providerId: providerId);
          final ended = expectLater(
            manager.prompt(key, const [AcpTextContent('one')]),
            throwsA(isA<AcpPromptNotSentException>()),
          );
          await _pump();
          await manager.cancelPrompt(key);
          expect(link().maySendAgain(promptIds.single), isFalse);
          link().lost(promptIds.single, maybeDelivered: false);
          await ended;
          await _pump();
          expect(statusOf(key), AcpPromptStatus.idle);
          expect(chat().error, isNull);
        });

        test('does not go out besides the same one typed again', () async {
          key = await start(providerId: providerId);
          final ended = expectLater(
            manager.prompt(key, const [AcpTextContent('one')]),
            throwsA(isA<AcpQueuedPromptCancelledException>()),
          );
          await _pump();
          final again = manager.prompt(key, const [AcpTextContent('one')]);
          await _pump();
          expect(link().maySendAgain(promptIds.single), isFalse);
          link().lost(promptIds.single, maybeDelivered: false);
          await ended;
          await _pump();
          expect(promptIds, hasLength(2));
          expect(textsOf(key), ['one']);
          expect(chat().error, isNull);
          wireOf(key).reply(promptIds.last, _endTurn);
          await again;
        });

        test('is offered again when it may have arrived', () async {
          key = await start(providerId: providerId);
          final ended = expectLater(
            manager.prompt(key, const [AcpTextContent('one')]),
            throwsA(
              predicate<Object>(
                (error) =>
                    classifyAcpPromptFailure(error) == AcpPromptFailure.lost,
              ),
            ),
          );
          await _pump();
          link().lost(promptIds.single, maybeDelivered: true);
          await ended;
          await _pump();
          expect(statusOf(key), AcpPromptStatus.idle);
        });
      });
    }

    test('input for a running turn that a break in the network took does not '
        'go out once the user stopped the turn', () async {
      final steers = steerIds = [];
      final key = await start(providerId: AcpBuiltinProviderIds.codex);
      final turn = manager.prompt(key, const [AcpTextContent('one')]);
      final queued = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      final steering = manager.steerQueuedPrompt(
        key,
        manager.state
            .byKeyValue(key.value)!
            .timeline
            .queuedPrompts
            .single
            .messageId!,
      );
      await _pump();
      final link = (wireOf(key) as _BreakingLink).openRequests;
      expect(link.maySendAgain(steers.single), isTrue);
      await manager.cancelPrompt(key);
      expect(link.maySendAgain(steers.single), isFalse);
      link.lost(steers.single, maybeDelivered: false);
      // It waits for its own turn again.
      expect(await steering, AcpSteeringOutcome.declined);
      wireOf(key).reply(promptIds.single, const {'stopReason': 'cancelled'});
      await turn;
      await _pump();
      wireOf(key).reply(promptIds.last, _endTurn);
      expect((await queued).stopReason, AcpStopReason.endTurn);
      expect(promptIds, hasLength(2));
    });

    test('a turn that ends while a reattach sets up ends as soon as that is '
        'done', () async {
      final key = await start();
      turnsInFlight = 1;
      duringSetup = (wire) {
        turnsInFlight = 0;
        wire.reply('prompt-phone', _endTurn);
      };
      await reattach(key);
      await untilIdle(key);
    });

    test('a response during a setup that joins no turn is forgotten', () async {
      final key = await start();
      duringSetup = (wire) => wire.reply('old', _endTurn);
      await reattach(key);
      expect(statusOf(key), AcpPromptStatus.idle);
      connector.statusCount = 0;
      final gate = connector.answerGate = Completer<void>();
      await peerTurn(key);
      await _pump();
      expect(connector.statusCount, 0);
      gate.complete();
    });

    group('a prompt held back while a new app process loads the chat', () {
      Future<AcpSessionKey> openAfresh(
        void Function(FakeAcpTransport wire, AcpSessionKey key) load,
      ) async {
        final key = await start();
        await manager.dispose();
        build();
        onLoad = (wire) => load(wire, key);
        await manager.reconnectSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.copilotCli,
          bridgeId: key.bridgeId,
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
        );
        return key;
      }

      void announce(FakeAcpTransport wire, AcpSessionKey key, String id) =>
          wire.notify(kAcpPeerPromptMethod, {
            'sessionId': key.acpSessionId,
            'requestId': id,
            'prompt': [
              {'type': 'text', 'text': id},
            ],
          });

      test('and answered then ends with one check', () async {
        var checks = 0;
        final key = await openAfresh((wire, key) {
          checks = connector.statusCount;
          announce(wire, key, 'one');
          announce(wire, key, 'two');
          wire
            ..reply('one', _endTurn)
            ..reply('two', _endTurn);
        });
        await untilIdle(key);
        await _pump();
        expect(textsOf(key), ['one', 'two']);
        expect(connector.statusCount, checks + 1);
      });

      test('is not taken to end with the one before it', () async {
        var checks = 0;
        final key = await openAfresh((wire, key) {
          checks = connector.statusCount;
          announce(wire, key, 'one');
          wire.reply('one', _endTurn);
          // A check now would find no turn, as the bridge may announce a
          // prompt just before it counts it.
          announce(wire, key, 'two');
        });
        await _pump();
        expect(textsOf(key), ['one', 'two']);
        expect(statusOf(key), AcpPromptStatus.streaming);
        expect(connector.statusCount, checks);
        wireOf(key).reply('two', _endTurn);
        await untilIdle(key);
        expect(connector.statusCount, checks + 1);
      });
    });

    void replayText(
      FakeAcpTransport wire,
      AcpSessionKey key,
      String text, {
      bool user = false,
    }) => wire.notify('session/update', {
      'sessionId': key.acpSessionId,
      'update': {
        'sessionUpdate': user ? 'user_message_chunk' : 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      },
    });

    test('a replayed prefix and live suffix survive a stale refresh', () async {
      final key = await start();
      replayPrefix = true;
      duringSetup = (wire) => replayText(wire, key, 'prefix');
      await joinTurn(key);
      agentSays(key, ' suffix');
      await _pump();
      expect(textsOf(key).join(), 'prefix suffix');
      expect(
        manager.state
            .byKeyValue(key.value)!
            .timeline
            .entries
            .whereType<AcpMessageEntry>()
            .single
            .startedAt,
        isNull,
      );
      onLoad = (wire) => replayText(wire, key, 'prefix');
      turnsInFlight = 0;
      wireOf(key).reply('prompt-phone', _endTurn);
      await untilIdle(key);
      expect(textsOf(key).join(), 'prefix suffix');
    });

    test('an older identical reply cannot hide the current prompt', () async {
      final key = await start();
      await joinTurn(key);
      replayText(wireOf(key), key, 'current prompt', user: true);
      agentSays(key, 'Done.');
      await _pump();
      onLoad = (wire) {
        replayText(wire, key, 'previous prompt', user: true);
        replayText(wire, key, 'Done.');
      };
      turnsInFlight = 0;
      wireOf(key).reply('prompt-phone', _endTurn);
      await untilIdle(key);
      expect(textsOf(key), ['current prompt', 'Done.']);
    });

    test(
      'a peer prompt during a stale refresh keeps the previous reply',
      () async {
        final key = await start();
        await joinTurn(key);
        agentSays(key, 'final message');
        await _pump();
        onLoad = (wire) {
          onLoad = null;
          replayText(wire, key, 'older', user: true);
          wire.notify(kAcpPeerPromptMethod, {
            'sessionId': key.acpSessionId,
            'requestId': 'new-turn',
            'prompt': [
              {'type': 'text', 'text': 'follow up'},
            ],
          });
        };
        turnsInFlight = 0;
        wireOf(key).reply('prompt-phone', _endTurn);
        for (var i = 0; i < 10; i++) {
          await _pump();
        }
        expect(
          textsOf(key),
          containsAllInOrder(['final message', 'follow up']),
        );
      },
    );

    for (final complete in [false, true]) {
      test('replayed history with the same words in an earlier turn '
          '(complete: $complete)', () async {
        final key = await start();
        await joinTurn(key);
        agentSays(key, 'same words');
        await _pump();
        onLoad = (wire) {
          agentSays(key, 'same words');
          wire.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'user_message_chunk',
              'content': {'type': 'text', 'text': 'the latest prompt'},
            },
          });
          if (complete) agentSays(key, 'same words');
        };
        turnsInFlight = 0;
        wireOf(key).reply('prompt-phone', _endTurn);
        await untilIdle(key);
        await _pump();
        if (complete) {
          expect(textsOf(key), [
            'same words',
            'the latest prompt',
            'same words',
          ]);
        } else {
          expect(textsOf(key), ['same words']);
          expect(
            manager.state.byKeyValue(key.value)!.earlierMessages,
            AcpEarlierMessages.onHost,
          );
        }
      });
    }

    test(
      'a late history write keeps the live reply and drains the queue once',
      () async {
        final key = await start();
        await joinTurn(key);
        final wire = wireOf(key);
        final waiting = manager.prompt(key, const [AcpTextContent('next')]);
        await _pump();
        expect(promptIds, isEmpty);
        agentSays(key, 'the live final reply');
        await _pump();
        expect(textsOf(key), contains('the live final reply'));
        var reads = 0;
        onLoad = (wire) {
          reads++;
          // The agent has saved earlier history but not this completed reply.
          wire.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'user_message_chunk',
              'content': {'type': 'text', 'text': 'earlier prompt'},
            },
          });
        };
        turnsInFlight = 0;
        wire.reply('prompt-phone', _endTurn);
        for (var i = 0; promptIds.isEmpty && i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(promptIds, hasLength(1));
        wire.reply(promptIds.single, _endTurn);
        await waiting;
        await untilIdle(key);
        expect(reads, 1);
        expect(textsOf(key), contains('the live final reply'));
        expect(promptIds, hasLength(1));
      },
    );

    test('after a reattach the setup is read again before a prompt that '
        'waited is sent', () async {
      final key = await start();
      turnsInFlight = 1;
      await reattach(key);
      expect(statusOf(key), AcpPromptStatus.streaming);
      final wire = wireOf(key);
      final waiting = manager.prompt(key, const [AcpTextContent('next')]);
      await _pump();
      expect(promptIds, isEmpty);
      wire.methods.clear();
      turnsInFlight = 0;
      wire.reply('prompt-phone', _endTurn);
      while (promptIds.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(wire.methods.last, 'session/prompt');
      expect(
        wire.methods.where((m) => m == 'session/load' || m == 'session/resume'),
        hasLength(1),
      );
      expect(promptIds, hasLength(1));
      wire.reply(promptIds.single, _endTurn);
      await waiting;
      await untilIdle(key);
    });

    test('the end of a prompt the bridge sent from its queue before this '
        'chat attached ends the turn', () async {
      connector.sharesQueue = true;
      final key = await start();
      turnsInFlight = 1;
      await reattach(key);
      expect(statusOf(key), AcpPromptStatus.streaming);
      connector.statusCount = 0;
      void done(String sessionId, {bool busy = false}) => wireOf(key)
          .notify(kAcpQueueDoneMethod, {
            'sessionId': sessionId,
            if (busy) 'busy': true,
            'id': 'queued',
            'requestId': 'monkeymux-host-1',
            'result': _endTurn,
          });
      done('another-chat');
      // A steer it does not know of still runs.
      done(key.acpSessionId, busy: true);
      await _pump();
      expect(connector.statusCount, 0);
      turnsInFlight = 0;
      done(key.acpSessionId);
      await untilIdle(key);
      expect(connector.statusCount, 1);
    });

    group('an ACP v2 turn that ends during a break in the network', () {
      late AcpSessionKey key;
      _BreakingLink link() => wireOf(key) as _BreakingLink;
      AcpSessionState chat() => manager.state.byKeyValue(key.value)!;
      void state(String state) => link().notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'state_update',
          'state': state,
          if (state == 'idle') 'stopReason': 'end_turn',
        },
      });
      void taken() =>
          link().reply(promptIds.last, {'messageId': 'm${promptIds.length}'});

      setUp(() async {
        protocolVersion = 2;
        key = await start();
      });

      Future<void> nextTurnEnds() async {
        link().replays = false;
        final next = manager.prompt(key, const [AcpTextContent('next')]);
        await _pump();
        taken();
        state('running');
        await _pump();
        expect(statusOf(key), AcpPromptStatus.streaming);
        state('idle');
        expect((await next).stopReason, AcpStopReason.endTurn);
        await _pump();
        expect(statusOf(key), AcpPromptStatus.idle);
      }

      for (final missed in ['the end', 'all of it']) {
        test('ends, with $missed missed', () async {
          final sent = manager.prompt(key, const [AcpTextContent('one')]);
          await _pump();
          link().replays = missed == 'all of it';
          taken();
          state('running');
          await _pump();
          expect(statusOf(key), AcpPromptStatus.streaming);
          link().replays = true;
          state('idle');
          expect((await sent).stopReason, AcpStopReason.endTurn);
          await _pump();
          expect(statusOf(key), AcpPromptStatus.idle);
          await nextTurnEnds();
        });
      }

      for (final steers in [false, true]) {
        final what = steers ? 'input for a running turn' : 'a prompt';

        /// Sends it, and returns its end.
        Future<Future<AcpPromptResult>> send() async {
          if (!steers) {
            final sent = manager.prompt(key, const [AcpTextContent('one')]);
            await _pump();
            return sent;
          }
          key = await start(providerId: AcpBuiltinProviderIds.claudeAgent);
          final first = manager.prompt(key, const [AcpTextContent('one')]);
          await _pump();
          taken();
          state('running');
          await _pump();
          late String queued;
          final sent = manager.prompt(key, const [
            AcpTextContent('two'),
          ], onQueued: (id) => queued = id);
          await _pump();
          unawaited(manager.steerQueuedPrompt(key, queued));
          await _pump();
          link().replays = true;
          state('idle');
          expect((await first).stopReason, AcpStopReason.endTurn);
          expect(promptIds, hasLength(2));
          return sent;
        }

        test(
          'a fresh running state supersedes an earlier replayed idle for $what',
          () async {
            delivery = AcpInputDelivery.delivered;
            final sent = await send();
            link().replays = true;
            state('idle');
            state('running');
            taken();
            await _pump();
            expect(statusOf(key), AcpPromptStatus.streaming);
            state('idle');
            expect((await sent).stopReason, AcpStopReason.endTurn);
            await _pump();
            expect(statusOf(key), AcpPromptStatus.idle);
          },
        );

        test('ends, with the answer to $what after the end', () async {
          delivery = AcpInputDelivery.delivered;
          final sent = await send();
          link().replays = true;
          state('running');
          state('idle');
          taken();
          expect((await sent).stopReason, AcpStopReason.endTurn);
          await _pump();
          expect(statusOf(key), AcpPromptStatus.idle);
          await nextTurnEnds();
        });

        for (final replayed in [true, false]) {
          test(
            'does not end $what that waits for the chat to catch up (replay: $replayed)',
            () async {
              delivery = AcpInputDelivery.notSent;
              final sent = await send();
              link().replays = replayed;
              state('running');
              state('idle');
              await _pump();
              link().replays = false;
              taken();
              await _pump();
              expect(statusOf(key), AcpPromptStatus.streaming);
              state('running');
              state('idle');
              expect((await sent).stopReason, AcpStopReason.endTurn);
            },
          );
        }
      }

      test('ends too when it was not sent from here', () async {
        state('running');
        await _pump();
        expect(chat().hasActiveWork, isTrue);
        link().replays = true;
        state('idle');
        await _pump();
        expect(chat().hasActiveWork, isFalse);
        await nextTurnEnds();
      });

      test('is history before the agent said anything here', () async {
        link().replays = true;
        state('running');
        await _pump();
        expect(chat().hasActiveWork, isFalse);
        await nextTurnEnds();
      });
    });

    test('an ACP v2 agent that reports idle ends the turn', () async {
      protocolVersion = 2;
      final key = await start();
      await peerTurn(key);
      void state(String state) => wireOf(key).notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'state_update',
          'state': state,
          if (state == 'idle') 'stopReason': 'end_turn',
        },
      });
      // Its answer to the prompt only says that it took it.
      wireOf(key).reply('prompt-phone', const {'messageId': 'm1'});
      state('running');
      await _pump();
      expect(connector.statusCount, 0);
      turnsInFlight = 0;
      state('idle');
      await untilIdle(key);
      expect(connector.statusCount, 1);
    });
  });
}
