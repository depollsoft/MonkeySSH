// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_peer.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

Future<void> _pump() => pumpAcpEventLoop();

/// Waits for [condition], for a while at most, and then a little longer for
/// anything that should not follow it.
Future<void> _settle(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  await Future<void>.delayed(const Duration(milliseconds: 40));
}

const _a = 'monkeyssh-user-q-a';
const _b = 'monkeyssh-user-q-b';

/// A prompt as the bridge lists it. It leaves out the content of one this
/// client already has.
Map<String, Object?> _listed(
  String id, {
  int rev = 1,
  String? text,
  bool held = false,
}) => {
  'id': id,
  'rev': rev,
  if (text != null)
    'prompt': [
      {'type': 'text', 'text': text},
    ],
  if (held) 'held': true,
};

String _text(AcpMessageEntry entry) =>
    entry.content.whereType<AcpTextContent>().map((block) => block.text).join();

typedef _Waiting = ({
  Future<AcpPromptResult> first,
  Future<AcpPromptResult> second,
  String id,
  String messageId,
});

/// Registers tests for a chat whose bridge keeps the queue of prompts.
void registerDomainServicesAcpSessionManagerSharedQueueTests() {
  group('acp_session_manager_shared_queue', () {
    late AppDatabase database;
    late FakeAcpBridgeConnector connector;
    late AcpSessionManager manager;
    late List<Object> promptIds;
    late List<String> promptTexts;
    var turnsInFlight = 0;
    // What a bridge says with its hello, to a chat that opens later.
    void Function(FakeAcpTransport wire)? primed;
    // Runs as the bridge is asked for its status.
    void Function()? duringStatus;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      turnsInFlight = 0;
      primed = null;
      duringStatus = null;
      promptIds = <Object>[];
      promptTexts = <String>[];
      connector = FakeAcpBridgeConnector(
        metadataBuilder: (bridgeId) {
          duringStatus?.call();
          return fakeAcpBridgeMetadata(
            bridgeId,
            inFlightTurnCount: turnsInFlight,
          );
        },
        transportFactory: (_, _, _, {required takeOver}) {
          final wire = FakeAcpTransport(
            onRequest: (wire, id, method, params) {
              if (method != 'session/prompt') return false;
              // The test ends this device's turns itself.
              promptIds.add(id);
              promptTexts.add(
                (params['prompt']! as List)
                    .cast<Map<Object?, Object?>>()
                    .map((block) => block['text'])
                    .join(),
              );
              return true;
            },
          );
          primed?.call(wire);
          return wire;
        },
      )..sharesQueue = true;
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        detachedTurnPollInterval: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        await manager.dispose();
        await database.close();
      });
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

    AcpSessionState stateOf(AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)!;

    List<Map<String, Object?>> ops(AcpSessionKey key) =>
        connector.queueOps[key.bridgeId] ?? const [];

    List<String> queuedTexts(AcpSessionKey key) =>
        stateOf(key).timeline.queuedPrompts.map(_text).toList();

    List<String> sentTexts(AcpSessionKey key) => [
      for (final entry in stateOf(
        key,
      ).timeline.entries.whereType<AcpMessageEntry>())
        if (entry.role == AcpMessageRole.user) _text(entry),
    ];

    void answer(
      AcpSessionKey key,
      Map<String, Object?> op, {
      bool ok = true,
      String? reason,
    }) => wireOf(key).notify(kAcpQueueReplyMethod, {
      'ref': op['ref'],
      'ok': ok,
      'reason': ?reason,
    });

    void queueIs(AcpSessionKey key, List<Map<String, Object?>> prompts) =>
        wireOf(key).notify(kAcpQueueMethod, {
          'sessionId': key.acpSessionId,
          'prompts': prompts,
        });

    /// The bridge sends the prompt it has queued as [id].
    void bridgeSends(
      AcpSessionKey key,
      String id,
      String text, {
      String requestId = 'monkeymux-host-1',
    }) => wireOf(key).notify(kAcpPeerPromptMethod, {
      'sessionId': key.acpSessionId,
      'requestId': requestId,
      'queueId': id,
      'prompt': [
        {'type': 'text', 'text': text},
      ],
    });

    void turnDone(
      AcpSessionKey key,
      String id, {
      String requestId = 'monkeymux-host-1',
      Map<String, Object?>? result,
      Map<String, Object?>? error,
      bool busy = false,
    }) => wireOf(key).notify(kAcpQueueDoneMethod, {
      'sessionId': key.acpSessionId,
      'id': id,
      'requestId': requestId,
      'result': ?result,
      'error': ?error,
      if (busy) 'busy': true,
    });

    /// Another device's turn runs, so the session is busy.
    Future<void> anotherDevicesTurn(AcpSessionKey key) async {
      turnsInFlight = 1;
      wireOf(key).notify(kAcpPeerPromptMethod, {
        'sessionId': key.acpSessionId,
        'requestId': 'prompt-phone',
        'prompt': [
          {'type': 'text', 'text': 'running'},
        ],
      });
      await _pump();
    }

    /// Sends `one` from this device, and queues [text] behind it in the
    /// bridge.
    Future<_Waiting> queueBehindTurn(
      AcpSessionKey key, {
      String text = 'two',
    }) async {
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      final second = manager.prompt(key, [AcpTextContent(text)]);
      await _pump();
      final add = ops(key).last;
      answer(key, add);
      final id = add['id']! as String;
      queueIs(key, [_listed(id)]);
      await _pump();
      return (
        first: first,
        second: second,
        id: id,
        messageId: stateOf(key).timeline.queuedPrompts.last.messageId!,
      );
    }

    void transportIs(AcpSessionKey key, MonkeyMuxAcpTransportStatus status) =>
        connector.stateControllers.last.add(
          MonkeyMuxAcpTransportState(
            status: status,
            bridgeId: key.bridgeId,
            lastDeliveredSequence: 0,
          ),
        );

    test('a prompt sent to an idle chat goes from this device, and one that '
        'has to wait goes to the bridge, which sends it', () async {
      final key = await start();
      final wire = wireOf(key);
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      expect(promptTexts, ['one']);
      expect(ops(key), isEmpty);

      final second = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      final add = ops(key).single;
      expect(add['op'], 'add');
      expect(add['sessionId'], key.acpSessionId);
      expect(add['prompt'], [
        allOf(containsPair('type', 'text'), containsPair('text', 'two')),
      ]);
      expect(add.containsKey('first'), isFalse);
      final id = add['id']! as String;
      // Named as a prompt of this app's, so every device offers to change
      // it.
      expect(id, startsWith('monkeyssh-user-'));
      expect(queuedTexts(key), ['two']);
      // What the bridge said before it had the prompt does not lose it.
      queueIs(key, const []);
      await _pump();
      expect(queuedTexts(key), ['two']);
      answer(key, add);
      queueIs(key, [_listed(id)]);
      await _pump();
      expect(queuedTexts(key), ['two']);

      wire.reply(promptIds.single, const {'stopReason': 'end_turn'});
      await first;
      await _pump();
      // It is the bridge's to send.
      expect(promptTexts, ['one']);
      expect(queuedTexts(key), ['two']);

      turnsInFlight = 1;
      bridgeSends(key, id, 'two');
      queueIs(key, const []);
      await _pump();
      expect(queuedTexts(key), isEmpty);
      expect(sentTexts(key), ['one', 'two']);
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);
      // The agent's echo of it is the prompt already shown.
      wire.notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'two'},
        },
      });
      await _pump();
      expect(sentTexts(key), ['one', 'two']);

      // No response for the bridge's request arrives here.
      var settled = false;
      unawaited(second.whenComplete(() => settled = true));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(settled, isFalse);

      turnDone(key, id, result: const {'stopReason': 'max_tokens'});
      expect((await second).stopReason, AcpStopReason.maxTokens);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
      expect(stateOf(key).lastStopReason, AcpStopReason.maxTokens);
      expect(promptTexts, ['one']);
      expect(sentTexts(key), ['one', 'two']);
    });

    test('the prompt this device is sending reaches the bridge before the '
        'ones that wait behind it', () async {
      final key = await start();
      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      final sentAtAdd = <int>[];
      connector.onQueueOp = (_, op) {
        if (op['op'] == 'add') sentAtAdd.add(promptTexts.length);
      };
      manager.prompt(key, const [AcpTextContent('one')]).ignore();
      manager.prompt(key, const [AcpTextContent('two')]).ignore();
      await _pump();
      // Neither can go anywhere yet.
      expect(promptTexts, isEmpty);
      expect(ops(key), isEmpty);

      transportIs(key, MonkeyMuxAcpTransportStatus.connected);
      await _pump();
      expect(promptTexts, ['one']);
      expect(ops(key).single['prompt'], [containsPair('text', 'two')]);
      expect(sentAtAdd, [1]);
    });

    test("the bridge's turn that the status showed over first still says "
        'how it ended', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      bridgeSends(key, waiting.id, 'two');
      queueIs(key, const []);
      // The bridge's status counts no turn.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);

      turnDone(key, waiting.id, result: const {'stopReason': 'max_tokens'});
      expect((await waiting.second).stopReason, AcpStopReason.maxTokens);
      expect(stateOf(key).lastStopReason, AcpStopReason.maxTokens);
    });

    test('history the bridge no longer had is loaded after a turn the bridge '
        'started', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      turnsInFlight = 1;
      bridgeSends(key, waiting.id, 'two');
      queueIs(key, const []);
      await _pump();
      connector.errorControllers.last.add(
        const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.replayOverflow,
          'overflow',
        ),
      );
      await _pump();
      expect(wireOf(key).methods, isNot(contains('session/load')));

      // The bridge reports the end before the status shows it.
      turnDone(key, waiting.id, result: const {'stopReason': 'end_turn'});
      turnsInFlight = 0;
      await waiting.second;
      await _settle(
        () =>
            wireOf(key).methods.contains('session/load') &&
            stateOf(key).promptStatus == AcpPromptStatus.idle,
      );
      expect(
        wireOf(key).methods.where((method) => method == 'session/load'),
        hasLength(1),
      );
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    void losesHistory() => connector.errorControllers.last.add(
      const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.replayOverflow,
        'overflow',
      ),
    );

    Iterable<String> loadsAndPrompts(AcpSessionKey key) => wireOf(key).methods
        .where(
          (method) => method == 'session/load' || method == 'session/prompt',
        );

    test('a prompt written right after a gap was found waits here for the '
        'history', () async {
      final key = await start();
      losesHistory();
      await Future<void>.delayed(Duration.zero);
      manager.prompt(key, const [AcpTextContent('one')]).ignore();
      await _settle(() => promptTexts.isNotEmpty);

      expect(ops(key), isEmpty);
      expect(loadsAndPrompts(key), ['session/load', 'session/prompt']);
      expect(promptTexts, ['one']);
    });

    test('a gap found while the bridge is asked for its status holds the '
        'next prompt', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      duringStatus = () {
        turnsInFlight = 0;
        losesHistory();
        duringStatus = () {
          duringStatus = null;
          manager.prompt(key, const [AcpTextContent('late')]).ignore();
        };
      };
      await _settle(() => promptTexts.isNotEmpty);

      expect(ops(key), isEmpty);
      expect(loadsAndPrompts(key), ['session/load', 'session/prompt']);
      expect(promptTexts, ['late']);
    });

    test('a prompt written as the history is about to load waits here for '
        'it', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      losesHistory();
      await _pump();
      // While a turn runs the bridge takes prompts as ever, and sends them
      // even when this device goes away.
      manager.prompt(key, const [AcpTextContent('early')]).ignore();
      await _pump();
      final add = ops(key).single;
      expect(add['op'], 'add');
      answer(key, add);
      // It sends that one, whose turn ends.
      bridgeSends(key, add['id']! as String, 'early');
      queueIs(key, const []);
      await _pump();

      duringStatus = () {
        duringStatus = null;
        turnsInFlight = 0;
        manager.prompt(key, const [AcpTextContent('late')]).ignore();
      };
      await _settle(() => promptTexts.isNotEmpty);
      expect(ops(key), [add]);
      expect(loadsAndPrompts(key), ['session/load', 'session/prompt']);
      expect(promptTexts, ['late']);
    });

    test("a steer that still runs keeps the chat busy after the bridge's "
        'turn is reported', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      turnsInFlight = 1;
      bridgeSends(key, waiting.id, 'two');
      queueIs(key, const []);
      await _pump();

      turnDone(
        key,
        waiting.id,
        result: const {'stopReason': 'end_turn'},
        busy: true,
      );
      await waiting.second;
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);

      turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
    });

    test('a prompt the agent refused leaves the conversation, and one it '
        'failed after starting stays', () async {
      final key = await start();
      final wire = wireOf(key);
      final waiting = await queueBehindTurn(key);
      wire.reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      turnsInFlight = 1;
      bridgeSends(key, waiting.id, 'two');
      queueIs(key, const []);
      await _pump();
      expect(sentTexts(key), ['one', 'two']);

      turnDone(key, waiting.id, error: const {'code': -32000, 'message': 'no'});
      await expectLater(
        waiting.second,
        throwsA(
          isA<AcpRemoteException>().having((e) => e.message, 'message', 'no'),
        ),
      );
      expect(sentTexts(key), ['one']);
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
      expect(stateOf(key).error, isNotNull);
      turnsInFlight = 0;

      // The next one gets an answer started before it fails.
      final third = manager.prompt(key, const [AcpTextContent('three')]);
      await _pump();
      expect(promptTexts, ['one', 'three']);
      final fourth = manager.prompt(key, const [AcpTextContent('four')]);
      await _pump();
      final add = ops(key).last;
      answer(key, add);
      wire.reply(promptIds.last, const {'stopReason': 'end_turn'});
      await third;
      turnsInFlight = 1;
      bridgeSends(key, add['id']! as String, 'four', requestId: 'host-2');
      wire.notify('session/update', {
        'sessionId': key.acpSessionId,
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': 'Working on it'},
        },
      });
      await _pump();
      turnDone(
        key,
        add['id']! as String,
        requestId: 'host-2',
        error: const {'code': -32000, 'message': 'broke'},
      );
      await expectLater(
        fourth,
        throwsA(isA<AcpPromptFailedMidTurnException>()),
      );
      expect(sentTexts(key), ['one', 'three', 'four']);
    });

    test("a turn of the bridge's that was cancelled ends as cancelled, not "
        'as a failure', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      turnsInFlight = 1;
      bridgeSends(key, waiting.id, 'two');
      await _pump();

      turnDone(
        key,
        waiting.id,
        error: const {'code': -32800, 'message': 'Request cancelled'},
      );
      expect((await waiting.second).stopReason, AcpStopReason.cancelled);
      expect(sentTexts(key), ['one', 'two']);
      expect(stateOf(key).error, isNull);
      expect(stateOf(key).lastStopReason, AcpStopReason.cancelled);
    });

    test('a prompt another device queued shows here with its controls, and '
        'what that device does to it shows too', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'first')]);
      await _pump();
      final shown = stateOf(key).timeline.queuedPrompts.single;
      expect(shown.messageId, _a);
      // Steer, edit and cancel are offered for a prompt of this app's.
      expect(shown.isLocalPrompt, isTrue);
      expect(_text(shown), 'first');
      // The bridge has it already.
      expect(ops(key), isEmpty);
      // Another chat's queue is not this one's.
      wireOf(key).notify(kAcpQueueMethod, {
        'sessionId': 'another-session',
        'prompts': [_listed(_b, text: 'elsewhere')],
      });
      await _pump();
      expect(queuedTexts(key), ['first']);

      // Edited there, then another put ahead of it.
      queueIs(key, [_listed(_a, rev: 2, text: 'first, edited')]);
      await _pump();
      expect(queuedTexts(key), ['first, edited']);
      queueIs(key, [_listed(_b, rev: 3, text: 'second'), _listed(_a, rev: 2)]);
      await _pump();
      expect(queuedTexts(key), ['second', 'first, edited']);

      // Cancelled there.
      queueIs(key, [_listed(_a, rev: 2)]);
      await _pump();
      expect(queuedTexts(key), ['first, edited']);

      // The turn ends, and it is still the bridge's to send.
      turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(stateOf(key).promptStatus, AcpPromptStatus.idle);
      expect(promptTexts, isEmpty);
      expect(queuedTexts(key), ['first, edited']);

      bridgeSends(key, _a, 'first, edited');
      queueIs(key, const []);
      await _pump();
      expect(queuedTexts(key), isEmpty);
      expect(sentTexts(key), ['running', 'first, edited']);
    });

    test('a chat opened after the bridge said what waits shows it, with the '
        'content it was given once', () async {
      final key = await start();
      primed = (wire) => wire
        ..notify(kAcpQueueMethod, {
          'sessionId': key.acpSessionId,
          'prompts': [_listed(_a, text: 'first')],
        })
        // The bridge names it alone from here on.
        ..notify(kAcpQueueMethod, {
          'sessionId': key.acpSessionId,
          'prompts': [
            _listed(_b, rev: 2, text: 'second'),
            _listed(_a),
            // Not one it gave the content of.
            _listed('monkeyssh-user-q-c', rev: 3),
            {'id': '', 'rev': 4},
            'not a prompt',
          ],
        })
        ..notify(kAcpQueueMethod, {'sessionId': 'another', 'prompts': 7})
        ..notify(kAcpQueueMethod, {
          'sessionId': 'another-session',
          'prompts': [_listed('monkeyssh-user-q-d', text: 'elsewhere')],
        });
      await manager.detachSession(key);
      await manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
        cwd: '/repo',
      );
      await _pump();
      expect(queuedTexts(key), ['second', 'first']);
    });

    test('a prompt cancelled here leaves the bridge, and does not come back '
        'with what the bridge said before it heard', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'first'), _listed(_b, text: 'second')]);
      await _pump();

      expect(manager.cancelQueuedPrompt(key, _a), isTrue);
      final remove = ops(key).single;
      expect(remove['op'], 'remove');
      expect(remove['id'], _a);
      expect(remove['sessionId'], key.acpSessionId);
      expect(queuedTexts(key), ['second']);

      queueIs(key, [_listed(_a), _listed(_b)]);
      await _pump();
      expect(queuedTexts(key), ['second']);

      answer(key, remove);
      queueIs(key, [_listed(_b)]);
      await _pump();
      expect(queuedTexts(key), ['second']);
    });

    test('a prompt open in the composer when it goes to the bridge is held '
        'there', () async {
      final key = await start();
      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      manager.prompt(key, const [AcpTextContent('one')]).ignore();
      manager.prompt(key, const [AcpTextContent('two')]).ignore();
      await _pump();
      final messageId = stateOf(key).timeline.queuedPrompts.last.messageId!;
      expect(manager.beginEditingQueuedPrompt(key, messageId), isNotNull);
      // It is not the bridge's yet.
      expect(ops(key), isEmpty);

      transportIs(key, MonkeyMuxAcpTransportStatus.connected);
      await _pump();
      expect(promptTexts, ['one']);
      expect([for (final op in ops(key)) op['op']], ['add', 'hold']);
      expect(ops(key).last['id'], ops(key).first['id']);
    });

    test('editing a prompt holds it in the bridge, which takes the edit or '
        'lets it go', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      final editing = manager.beginEditingQueuedPrompt(key, waiting.messageId);
      expect(editing!.whereType<AcpTextContent>().single.text, 'two');
      final hold = ops(key).last;
      expect(hold['op'], 'hold');
      expect(hold['id'], waiting.id);
      expect(stateOf(key).editingQueuedMessageId, waiting.messageId);
      answer(key, hold);
      await _pump();

      expect(
        manager.replaceQueuedPrompt(key, waiting.messageId, const [
          AcpTextContent('two, edited'),
        ]),
        isTrue,
      );
      final replace = ops(key).last;
      expect(replace['op'], 'replace');
      expect(replace['id'], waiting.id);
      expect(replace['prompt'], [containsPair('text', 'two, edited')]);
      expect(queuedTexts(key), ['two, edited']);
      expect(stateOf(key).editingQueuedMessageId, isNull);
      // The edit ended the hold.
      expect(ops(key).where((op) => op['op'] == 'release'), isEmpty);

      // Opened again and left as it was.
      manager
        ..beginEditingQueuedPrompt(key, waiting.messageId)
        ..endEditingQueuedPrompt(key, waiting.messageId);
      expect(ops(key).last['op'], 'release');
      expect(ops(key).last['id'], waiting.id);
      waiting.first.ignore();
      waiting.second.ignore();
    });

    for (final (confirmed, committed) in [
      (false, false),
      (true, false),
      (true, true),
    ]) {
      test(
        'Continue defers an unanswered add (verified=$confirmed, committed=$committed)',
        () async {
          final key = await start();
          await anotherDevicesTurn(key);
          manager.prompt(key, const [AcpTextContent('waiting')]).ignore();
          await _pump();
          final add = ops(key).single;
          expect(add['op'], 'add');
          await manager.detachSession(
            key,
            reason: AcpDetachReason.connectionLost,
          );
          final checking = Completer<void>();
          final result = Completer<bool>();
          addTearDown(() {
            if (!result.isCompleted) result.complete(false);
          });
          AcpResumeDecision? finish;
          final reconnecting = manager.reconnectSession(
            onResumeReady: (decision) => finish = decision,
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
            knownRemoteBridge: MonkeyMuxAcpBridgeMetadata(
              id: key.bridgeId,
              provider: 'Copilot CLI',
              providerId: key.providerId,
              sessionId: key.acpSessionId,
              commandHash: 'hash',
              state: MonkeyMuxAcpProviderState.running,
              clientCount: 1,
              pendingRequestCount: 0,
              inFlightTurnCount: 0,
              lastActivity: DateTime(2026),
              startedAt: DateTime(2026),
              nextSequence: 1,
            ),
            verifyResume: () {
              checking.complete();
              return result.future;
            },
          );
          await checking.future.timeout(const Duration(seconds: 5));
          transportIs(key, MonkeyMuxAcpTransportStatus.connected);
          await _pump();
          expect(ops(key), [add]);
          result.complete(confirmed);
          await reconnecting;
          await _pump();
          expect(ops(key), [add]);
          if (confirmed) {
            // Theme restoration can still be pending when the bridge is ready.
            expect(stateOf(key).status, AcpConnectionStatus.ready);
            transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
            await _pump();
            transportIs(key, MonkeyMuxAcpTransportStatus.connected);
            await _pump();
            expect(ops(key), [add]);
            await finish!(committed: committed);
            await _pump();
          }
          expect(stateOf(key).attached, committed);
          expect(ops(key), [add, if (committed) add]);
          expect(promptTexts, isEmpty);
        },
      );
    }

    test('a prompt still open in the composer when the connection comes '
        'back is held again, once', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      manager.beginEditingQueuedPrompt(key, waiting.messageId);
      answer(key, ops(key).last);
      await _pump();
      final before = ops(key).length;
      Future<void> reconnect() async {
        transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
        await _pump();
        transportIs(key, MonkeyMuxAcpTransportStatus.connected);
        await _pump();
      }

      // The bridge drops the hold of a device that stayed away, and says
      // nothing of it.
      await reconnect();
      final again = ops(key).sublist(before);
      expect([for (final op in again) op['op']], ['hold']);
      expect(again.single['id'], waiting.id);

      // Unanswered, it is written again as it was, and not a second one.
      await reconnect();
      expect(ops(key).sublist(before), [again.single, again.single]);

      // A prompt that is no longer open is not held.
      answer(key, again.single);
      manager.endEditingQueuedPrompt(key, waiting.messageId);
      answer(key, ops(key).last);
      await _pump();
      final closed = ops(key).length;
      await reconnect();
      expect(ops(key), hasLength(closed));
      waiting.first.ignore();
      waiting.second.ignore();
    });

    test('an edit made here is not undone by what the bridge said before it '
        'heard of it', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'theirs')]);
      await _pump();
      manager
        ..beginEditingQueuedPrompt(key, _a)
        ..replaceQueuedPrompt(key, _a, const [AcpTextContent('mine')]);
      final replace = ops(key).last;

      queueIs(key, [_listed(_a)]);
      await _pump();
      expect(queuedTexts(key), ['mine']);

      answer(key, replace);
      queueIs(key, [_listed(_a, rev: 2)]);
      await _pump();
      expect(queuedTexts(key), ['mine']);

      // The other device's next edit applies as before.
      queueIs(key, [_listed(_a, rev: 3, text: 'theirs again')]);
      await _pump();
      expect(queuedTexts(key), ['theirs again']);
    });

    test("a prompt another device's user has open cannot be changed or "
        'steered with here', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'first', held: true)]);
      await _pump();
      expect(manager.beginEditingQueuedPrompt(key, _a), isNull);
      expect(
        manager.replaceQueuedPrompt(key, _a, const [AcpTextContent('mine')]),
        isFalse,
      );
      expect(await manager.steerQueuedPrompt(key, _a), isNull);
      expect(ops(key), isEmpty);
      expect(queuedTexts(key), ['first']);

      // That user closed it.
      queueIs(key, [_listed(_a)]);
      await _pump();
      expect(manager.beginEditingQueuedPrompt(key, _a), isNotNull);
      expect(ops(key).single['op'], 'hold');
    });

    test('an edit the bridge will not hold the prompt for is closed, and '
        'changes nothing', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'first')]);
      await _pump();
      manager.beginEditingQueuedPrompt(key, _a);
      final hold = ops(key).single;
      // Another device's user opened it first.
      answer(key, hold, ok: false, reason: 'held');
      await _pump();
      expect(stateOf(key).editingQueuedMessageId, isNull);
      expect(
        manager.replaceQueuedPrompt(key, _a, const [AcpTextContent('mine')]),
        isFalse,
      );
      expect(ops(key), hasLength(1));
      expect(queuedTexts(key), ['first']);
    });

    test('a steer takes the prompt out of the bridge before it is '
        'sent', () async {
      final key = await start();
      final wire = wireOf(key);
      final waiting = await queueBehindTurn(key);
      final steer = manager.steerQueuedPrompt(key, waiting.messageId);
      await _pump();
      final take = ops(key).last;
      expect(take['op'], 'take');
      expect(take['id'], waiting.id);
      // The bridge would send it too, were it still queued there.
      expect(promptTexts, ['one']);
      // A second tap asks the bridge for nothing more.
      expect(await manager.steerQueuedPrompt(key, waiting.messageId), isNull);
      expect(ops(key).where((op) => op['op'] == 'take'), hasLength(1));

      answer(key, take);
      queueIs(key, const []);
      expect(await steer, AcpSteeringOutcome.injected);
      expect(promptTexts, ['one', 'two']);
      expect(queuedTexts(key), isEmpty);
      expect(ops(key).where((op) => op['op'] == 'add'), hasLength(1));

      wire
        ..reply(promptIds.first, const {'stopReason': 'end_turn'})
        ..reply(promptIds.last, const {'stopReason': 'end_turn'});
      await waiting.first;
      await waiting.second;
    });

    test('a steer with a prompt the bridge has sent since sends '
        'nothing', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      final steer = manager.steerQueuedPrompt(key, waiting.messageId);
      await _pump();
      answer(key, ops(key).last, ok: false, reason: 'gone');
      expect(await steer, isNull);
      await _pump();
      expect(promptTexts, ['one']);
      expect(queuedTexts(key), ['two']);
      waiting.first.ignore();
      waiting.second.ignore();
    });

    test('a prompt taken for a turn that ended first goes back to the '
        'front of the queue', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      final third = manager.prompt(key, const [AcpTextContent('three')]);
      await _pump();
      final addThird = ops(key).last;
      answer(key, addThird);
      queueIs(key, [_listed(waiting.id), _listed(addThird['id']! as String)]);
      await _pump();
      final thirdMessageId = stateOf(key)
          .timeline
          .queuedPrompts
          .last
          .messageId!;

      final steer = manager.steerQueuedPrompt(key, thirdMessageId);
      await _pump();
      final take = ops(key).last;
      expect(take['op'], 'take');
      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await waiting.first;
      await _pump();

      answer(key, take);
      expect(await steer, isNull);
      await _pump();
      final again = ops(key).last;
      expect(again['op'], 'add');
      expect(again['id'], addThird['id']);
      expect(again['first'], isTrue);
      expect(again['prompt'], [containsPair('text', 'three')]);
      // Neither is this device's to send.
      expect(promptTexts, ['one']);
      waiting.second.ignore();
      third.ignore();
    });

    test('a steer that interrupts the turn moves the prompt to the front of '
        'the bridge before the turn is cancelled', () async {
      final key = await start(providerId: AcpBuiltinProviderIds.codex);
      final wire = wireOf(key);
      final waiting = await queueBehindTurn(key);
      final third = manager.prompt(key, const [AcpTextContent('three')]);
      await _pump();
      final addThird = ops(key).last;
      answer(key, addThird);
      queueIs(key, [_listed(waiting.id), _listed(addThird['id']! as String)]);
      await _pump();
      int cancels() => wire.notifications
          .where((sent) => sent.method == 'session/cancel')
          .length;
      int? cancelsAtPromote;
      connector.onQueueOp = (_, op) {
        if (op['op'] == 'promote') cancelsAtPromote = cancels();
      };

      expect(
        await manager.steerQueuedPrompt(
          key,
          stateOf(key).timeline.queuedPrompts.last.messageId!,
        ),
        AcpSteeringOutcome.interrupted,
      );
      expect(ops(key).last['op'], 'promote');
      expect(ops(key).last['id'], addThird['id']);
      expect(cancelsAtPromote, 0);
      expect(cancels(), 1);
      expect(queuedTexts(key), ['three', 'two']);

      // The turn ends cancelled, and the bridge sends what is first.
      wire.reply(promptIds.single, const {'stopReason': 'cancelled'});
      await waiting.first;
      await _pump();
      expect(promptTexts, ['one']);
      waiting.second.ignore();
      third.ignore();
    });

    test('a prompt the bridge has no room for goes back to its '
        'sender', () async {
      final key = await start();
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      answer(key, ops(key).single, ok: false, reason: 'full');
      await expectLater(second, throwsA(isA<AcpPromptQueueFullException>()));
      expect(queuedTexts(key), isEmpty);

      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await first;
      await _pump();
      // Sent from here it could cross a prompt the bridge sends.
      expect(promptTexts, ['one']);
      // Nothing waits any more, so the next goes from this device.
      manager.prompt(key, const [AcpTextContent('three')]).ignore();
      await _pump();
      expect(promptTexts, ['one', 'three']);
    });

    test('changes the bridge has not answered are written again when the '
        'connection comes back', () async {
      final key = await start();
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      final add = ops(key).single;

      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      transportIs(key, MonkeyMuxAcpTransportStatus.connected);
      await _pump();
      // The same change, which the bridge takes twice without harm.
      expect(ops(key), [add, add]);

      // It had the first, and sent the prompt while this device was away:
      // the prompt is in the conversation, and stays there.
      turnsInFlight = 1;
      bridgeSends(key, add['id']! as String, 'two');
      answer(key, add, ok: false, reason: 'gone');
      await _pump();
      expect(queuedTexts(key), isEmpty);
      expect(sentTexts(key), ['one', 'two']);

      // An answered change is not written a third time.
      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      transportIs(key, MonkeyMuxAcpTransportStatus.connected);
      await _pump();
      expect(ops(key), hasLength(2));
      first.ignore();
      second.ignore();
    });

    test('a prompt queued again that the bridge sent or cancelled unseen '
        'leaves the queue', () async {
      final key = await start();
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      answer(key, ops(key).single, ok: false, reason: 'gone');
      await second;
      expect(queuedTexts(key), isEmpty);
      expect(sentTexts(key), ['one']);
      first.ignore();
    });

    test('a steer cut off by a dropped connection queues its prompt again, '
        'first', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      final steer = manager.steerQueuedPrompt(key, waiting.messageId);
      await _pump();
      expect(ops(key).last['op'], 'take');

      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      transportIs(key, MonkeyMuxAcpTransportStatus.connected);
      expect(await steer, isNull);
      await _pump();
      // The bridge may have given it up with nobody left to steer.
      final again = ops(key).last;
      expect(again['op'], 'add');
      expect(again['id'], waiting.id);
      expect(again['first'], isTrue);
      expect(ops(key).where((op) => op['op'] == 'take'), hasLength(1));
      expect(promptTexts, ['one']);
      waiting.first.ignore();
      waiting.second.ignore();
    });

    test(
      'a restored chat reports lost queue delivery without resending',
      () async {
        final key = await start();
        final waiting = await queueBehindTurn(key);
        waiting.first.ignore();
        final lost = expectLater(
          waiting.second,
          throwsA(isA<AcpConnectionClosedException>()),
        );
        await manager.detachSession(
          key,
          reason: AcpDetachReason.connectionLost,
        );
        final next = AcpSessionKey.of(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: 'restored',
          acpSessionId: key.acpSessionId,
        );
        connector.availableBridges
          ..clear()
          ..add(next.bridgeId);
        manager.adoptRestoredBridge(next, previousBridgeIds: [key.bridgeId]);
        final opened = await manager.reconnectSession(
          hostId: next.hostId,
          providerId: next.providerId,
          bridgeId: next.bridgeId,
          acpSessionId: next.acpSessionId,
          cwd: '/repo',
          restoredWindow: true,
        );
        expect(opened, isA<AcpSessionLaunchStarted>());
        await lost;
        expect(promptTexts, ['one']);
        expect(ops(next), isEmpty);
      },
    );

    test('closing the app leaves a prompt in the bridge queued, and hands '
        'back one that never got there', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      transportIs(key, MonkeyMuxAcpTransportStatus.reconnecting);
      await _pump();
      final third = manager.prompt(key, const [AcpTextContent('three')]);
      await _pump();
      expect(ops(key).where((op) => op['op'] == 'add'), hasLength(1));
      waiting.first.ignore();
      final outcomes = [
        expectLater(
          waiting.second,
          throwsA(isA<AcpPromptStaysQueuedException>()),
        ),
        expectLater(third, throwsA(isA<AcpPromptNotSentException>())),
      ];

      await manager.dispose();
      await Future.wait(outcomes);
      // The bridge is not told to drop it.
      expect(ops(key).where((op) => op['op'] == 'remove'), isEmpty);
    });

    test('a device that loses the input leaves a prompt in the bridge '
        'queued', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      waiting.first.ignore();
      final outcome = expectLater(
        waiting.second,
        throwsA(isA<AcpPromptStaysQueuedException>()),
      );
      transportIs(key, MonkeyMuxAcpTransportStatus.heldElsewhere);
      await outcome;
      await _pump();
      expect(queuedTexts(key), isEmpty);
      expect(ops(key).where((op) => op['op'] == 'remove'), isEmpty);
    });

    test('stopping the agent hands back a prompt its bridge had '
        'queued', () async {
      final key = await start();
      final waiting = await queueBehindTurn(key);
      waiting.first.ignore();
      final outcome = expectLater(
        waiting.second,
        throwsA(isA<AcpPromptNotSentException>()),
      );
      await manager.stopSession(key);
      await outcome;
    });

    test('a prompt the bridge could not send is first in the queue '
        'again', () async {
      final key = await start();
      await anotherDevicesTurn(key);
      queueIs(key, [_listed(_a, text: 'first'), _listed(_b, text: 'second')]);
      turnsInFlight = 0;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      bridgeSends(key, _a, 'first');
      queueIs(key, [_listed(_b)]);
      await _pump();
      expect(sentTexts(key), ['running', 'first']);
      expect(queuedTexts(key), ['second']);

      wireOf(key).notify(kAcpPeerPromptWithdrawnMethod, {
        'sessionId': key.acpSessionId,
        'requestId': 'monkeymux-host-1',
      });
      await _pump();
      expect(sentTexts(key), ['running']);
      expect(queuedTexts(key), ['first', 'second']);
      queueIs(key, [_listed(_a), _listed(_b)]);
      await _pump();
      expect(queuedTexts(key), ['first', 'second']);

      // Its turn's end is not expected any more.
      turnDone(key, _a, result: const {'stopReason': 'max_tokens'});
      await _pump();
      expect(queuedTexts(key), ['first', 'second']);
      expect(stateOf(key).lastStopReason, isNull);
    });

    test('a bridge that keeps no queue leaves the prompts with this '
        'device', () async {
      connector.sharesQueue = false;
      final key = await start();
      final first = manager.prompt(key, const [AcpTextContent('one')]);
      await _pump();
      final second = manager.prompt(key, const [AcpTextContent('two')]);
      await _pump();
      expect(ops(key), isEmpty);
      // What such a bridge says about a queue is not taken up.
      queueIs(key, [_listed(_a, text: 'first')]);
      await _pump();
      expect(queuedTexts(key), ['two']);

      wireOf(key).reply(promptIds.single, const {'stopReason': 'end_turn'});
      await first;
      await _pump();
      expect(promptTexts, ['one', 'two']);
      wireOf(key).reply(promptIds.last, const {'stopReason': 'end_turn'});
      await second;
    });
  });
}
