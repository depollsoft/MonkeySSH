// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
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

class _Agent extends FakeAcpTransport {
  _Agent({this.holdSetup = false, String? replaySession})
    : super(
        agentCapabilities: const <String, Object?>{
          'loadSession': true,
          'sessionCapabilities': <String, Object?>{'fork': <String, Object?>{}},
        },
        onRequest: (transport, id, method, _) {
          final agent = transport as _Agent;
          if (method == 'initialize' && replaySession != null) {
            agent
              ..notify('session/update', {
                'sessionId': replaySession,
                'update': {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': {'type': 'text', 'text': 'Bridge history'},
                },
              })
              // Only the bridge knows which subagent asked this question.
              ..notify('session/update', {
                'sessionId': replaySession,
                'update': {
                  'sessionUpdate': 'tool_call',
                  'toolCallId': 'interaction_1',
                  'title': 'Pick a strategy',
                  '_meta': {'parentToolUseId': 'launch'},
                },
              });
          }
          if (method == 'session/prompt') {
            agent.heldPromptId = id;
            return true;
          }
          if ((method == 'session/load' || method == 'session/resume') &&
              agent.holdSetup) {
            agent.heldSetupId = id;
            return true;
          }
          return false;
        },
      );

  Object? heldPromptId;
  Object? heldSetupId;
  bool holdSetup;

  void failPrompt(int code) =>
      replyError(heldPromptId, code, 'Request cancelled');

  void releaseSetup() => reply(heldSetupId, const <String, Object?>{});
}

class _Connector extends FakeAcpBridgeConnector {
  String? replaySession;
  final agents = <String, _Agent>{};
  bool holdSessionSetup = false;

  @override
  FakeAcpTransport Function(
    int hostId,
    String bridgeId,
    StreamController<MonkeyMuxAcpTransportState> states, {
    required bool takeOver,
  })
  get transportFactory =>
      (_, bridgeId, _, {required takeOver}) => agents[bridgeId] = _Agent(
        holdSetup: holdSessionSetup,
        replaySession: replaySession,
      );
}

Future<void> _pump() => pumpAcpEventLoop();

const _form = <String, Object?>{
  'mode': 'form',
  'message': 'Pick a strategy',
  'requestedSchema': {
    'type': 'object',
    'properties': {
      'strategy': {
        'type': 'string',
        'enum': ['safe', 'fast'],
      },
    },
    'required': ['strategy'],
  },
};

/// Registers tests from acp_session_manager_elicitation_test.dart.
void registerDomainServicesAcpSessionManagerElicitationTests() {
  group('acp_session_manager_elicitation', () {
    late AppDatabase database;
    late _Connector connector;
    late AcpSessionManager manager;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      final settings = SettingsService(database);
      connector = _Connector();
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(settings),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
    });

    tearDown(() async {
      await manager.dispose();
      await database.close();
    });

    Future<AcpSessionKey> start() async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      return (result as AcpSessionLaunchStarted).key;
    }

    AcpSessionState stateOf(AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)!;

    test('advertises elicitation modes during initialize', () async {
      final key = await start();
      expect(
        connector.agents[key.bridgeId]!.clientCapabilities!['elicitation'],
        {'form': {}, 'url': {}},
      );
    });

    test('surfaces a form elicitation and answers the submission', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..request('elicit-1', 'elicitation/create', {
          ..._form,
          'sessionId': key.acpSessionId,
        });
      await _pump();

      final pending = stateOf(key).pendingElicitations.single;
      expect(pending.requestKey, startsWith('s:elicit-1#'));
      expect(pending.request, isA<AcpFormElicitation>());

      await manager.acceptElicitation(
        key,
        pending.requestKey,
        content: {'strategy': 'safe'},
      );
      await _pump();
      expect(stateOf(key).pendingElicitations, isEmpty);
      expect(agent.responses['elicit-1']!['result'], {
        'action': 'accept',
        'content': {'strategy': 'safe'},
      });
      final response =
          stateOf(key).timeline.entries.single as AcpQuestionResponseEntry;
      expect(response.answers, [
        (question: 'Pick a strategy', answer: 'safe', note: null),
      ]);
      expect(stateOf(key).timeline.queuedPrompts, isEmpty);
    });

    test('records the selected interaction label but not approvals', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!;
      for (final id in ['interaction_1', 'shell']) {
        agent.request(id, 'session/request_permission', {
          'sessionId': key.acpSessionId,
          'toolCall': {'toolCallId': id, 'title': 'Which target?'},
          'options': [
            {'optionId': 'a', 'name': 'Staging', 'kind': 'allow_once'},
            {'optionId': 'b', 'name': 'Production', 'kind': 'allow_once'},
          ],
        });
        await _pump();
        final pending = stateOf(key).pendingPermissions.single;
        await manager.respondToPermission(key, pending.requestKey, 'a');
        await _pump();
      }
      final entries = stateOf(key).timeline.entries;
      expect(entries.whereType<AcpQuestionResponseEntry>().single.answers, [
        (question: 'Which target?', answer: 'Staging', note: null),
      ]);
      expect(entries.whereType<AcpMessageEntry>(), isEmpty);
    });

    test('the open chat borrows a question while the resumed chat keeps the answer', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!..holdSetup = true;
      final resuming = manager.resumeSessionInPlace(
        key,
        acpSessionId: 'stored',
      );
      await _pump();
      expect(agent.heldSetupId, isNotNull);
      agent.request('borrowed', 'elicitation/create', {
        ..._form,
        'sessionId': 'stored',
      });
      await _pump();
      await manager.acceptElicitation(
        key,
        stateOf(key).pendingElicitations.single.requestKey,
        content: {'strategy': 'safe'},
      );
      expect(stateOf(key).timeline.entries, isEmpty);
      agent.releaseSetup();
      final resumed = (await resuming as AcpSessionLaunchStarted).key;
      final answer = stateOf(resumed).timeline.entries
          .whereType<AcpQuestionResponseEntry>()
          .single;
      expect(answer.answers.single.answer, 'safe');
    });

    test(
      'a legacy interaction answer follows the parent of its requesting tool',
      () async {
        final key = await start();
        const id = 'interaction_1';
        connector.agents[key.bridgeId]!
          ..notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': id,
              'title': 'Which target?',
              '_meta': {
                'claudeCode': {'parentToolUseId': 'launch'},
              },
            },
          })
          ..request('pick', 'session/request_permission', {
            'sessionId': key.acpSessionId,
            'toolCall': {'toolCallId': id, 'title': 'Which target?'},
            'options': [
              {'optionId': 'a', 'name': 'Staging', 'kind': 'allow_once'},
            ],
          });
        await _pump();
        final pending = stateOf(key).pendingPermissions.single;
        await manager.respondToPermission(key, pending.requestKey, 'a');
        final entries = stateOf(key).timeline.entries;
        expect(
          entries.whereType<AcpToolCallEntry>().single.parentToolCallId,
          'launch',
        );
        expect(
          entries.whereType<AcpQuestionResponseEntry>().single.parentToolCallId,
          'launch',
        );
      },
    );

    test('an invalid form leaves no answer and can be retried', () async {
      final key = await start();
      connector.agents[key.bridgeId]!.request('form', 'elicitation/create', {
        ..._form,
        'sessionId': key.acpSessionId,
      });
      await _pump();
      final pending = stateOf(key).pendingElicitations.single;
      await expectLater(
        manager.acceptElicitation(
          key,
          pending.requestKey,
          content: {'strategy': 'unknown'},
        ),
        throwsArgumentError,
      );
      expect(stateOf(key).timeline.entries, isEmpty);
      await manager.acceptElicitation(
        key,
        pending.requestKey,
        content: {'strategy': 'fast'},
      );
      expect(
        stateOf(key).timeline.entries.single,
        isA<AcpQuestionResponseEntry>(),
      );
    });

    test(
      r'agent $/cancel_request removes the prompt from session state',
      () async {
        final key = await start();
        final agent = connector.agents[key.bridgeId]!
          ..request('perm-1', 'session/request_permission', {
            'sessionId': key.acpSessionId,
            'toolCall': {'toolCallId': 'call-1'},
            'options': [
              {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
            ],
          })
          ..request(2, 'elicitation/create', {
            ..._form,
            'sessionId': key.acpSessionId,
          });
        await _pump();
        expect(stateOf(key).pendingPermissions, hasLength(1));
        expect(stateOf(key).pendingElicitations, hasLength(1));

        agent
          ..notify(acpCancelRequestMethod, {'requestId': 'perm-1'})
          ..notify(acpCancelRequestMethod, {'requestId': 2});
        await _pump();
        expect(stateOf(key).pendingPermissions, isEmpty);
        expect(stateOf(key).pendingElicitations, isEmpty);
        expect(
          (agent.responses['perm-1']!['error']! as Map)['code'],
          acpRequestCancelledErrorCode,
        );
        expect(
          (agent.responses[2]!['error']! as Map)['code'],
          acpRequestCancelledErrorCode,
        );
      },
    );

    test('a question another device answered is dropped unanswered', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..request('elicit-1', 'elicitation/create', {
          ..._form,
          'sessionId': key.acpSessionId,
        });
      await _pump();
      final shown = stateOf(key).pendingElicitations.single;

      agent.notify(kAcpPeerRequestResolvedMethod, {'requestId': 'elicit-1'});
      await _pump();
      expect(stateOf(key).pendingElicitations, isEmpty);
      // The bridge already has the other device's answer.
      expect(agent.responses.containsKey('elicit-1'), isFalse);

      // A form submitted after that answers nothing.
      await expectLater(
        manager.acceptElicitation(
          key,
          shown.requestKey,
          content: {'strategy': 'safe'},
        ),
        throwsStateError,
      );
      expect(agent.responses.containsKey('elicit-1'), isFalse);
      expect(stateOf(key).timeline.entries, isEmpty);
    });

    test('an elicitation sent while a session loads is shown before the load '
        'finishes', () async {
      connector.holdSessionSetup = true;
      final reconnect = manager.reconnectSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        bridgeId: 'bridge-gone',
        acpSessionId: 'session-9',
        cwd: '/repo',
      );
      await _pump();
      final agent = connector.agents.values.single;
      expect(agent.heldSetupId, isNotNull);

      // The agent needs an answer before it can finish loading the session,
      // while the replayed transcript is still held back.
      agent.request('elicit-load', 'elicitation/create', {
        ..._form,
        'sessionId': 'session-9',
      });
      await _pump();
      final session = manager.state.sessions.single;
      expect(session.status, isNot(AcpConnectionStatus.ready));
      final pending = session.pendingElicitations.single;
      expect(pending.requestKey, startsWith('s:elicit-load#'));

      await manager.acceptElicitation(
        session.key,
        pending.requestKey,
        content: {'strategy': 'safe'},
      );
      await _pump();
      expect(agent.responses['elicit-load']!['result'], {
        'action': 'accept',
        'content': {'strategy': 'safe'},
      });
      agent.releaseSetup();
      expect(await reconnect, isA<AcpSessionLaunchStarted>());
      expect(manager.state.sessions.single.pendingElicitations, isEmpty);
      expect(
        manager.state.sessions.single.timeline.entries.single,
        isA<AcpQuestionResponseEntry>(),
      );
    });

    for (final (replay, interaction) in [
      (false, false),
      (true, false),
      (false, true),
    ]) {
      test(
        'an answer during load keeps the ${replay ? 'provider' : 'bridge'} history '
        'for a ${interaction ? 'choice' : 'form'}',
        () async {
          connector
            ..holdSessionSetup = true
            ..replaySession = 'stored'
            ..availableBridges.add('live');
          final loading = manager.reconnectSession(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.copilotCli,
            bridgeId: 'live',
            acpSessionId: 'stored',
            cwd: '/repo',
          );
          await _pump();
          final agent = connector.agents['live']!;
          expect(agent.methods, contains('session/load'));
          if (replay) {
            agent.notify('session/update', {
              'sessionId': 'stored',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Provider history'},
              },
            });
          }
          if (interaction) {
            agent.request('choice', 'session/request_permission', {
              'sessionId': 'stored',
              'toolCall': {
                'toolCallId': 'interaction_1',
                'title': 'Pick a strategy',
              },
              'options': [
                {'optionId': 'a', 'name': 'fast', 'kind': 'allow_once'},
              ],
            });
            await _pump();
            final chat = manager.state.sessions.single;
            await manager.respondToPermission(
              chat.key,
              chat.pendingPermissions.single.requestKey,
              'a',
            );
          } else {
            agent.request('during-load', 'elicitation/create', {
              ..._form,
              'sessionId': 'stored',
              if (!replay) 'toolCallId': 'interaction_1',
            });
            await _pump();
            final chat = manager.state.sessions.single;
            await manager.acceptElicitation(
              chat.key,
              chat.pendingElicitations.single.requestKey,
              content: {'strategy': 'fast'},
            );
          }
          agent.releaseSetup();
          expect(await loading, isA<AcpSessionLaunchStarted>());
          final entries = manager.state.sessions.single.timeline.entries;
          expect(entries, hasLength(replay ? 2 : 3));
          final message = entries.first as AcpMessageEntry;
          expect(
            (message.content.single as AcpTextContent).text,
            replay ? 'Provider history' : 'Bridge history',
          );
          final answer = entries.last as AcpQuestionResponseEntry;
          expect(answer.answers.single.answer, 'fast');
          if (!replay) {
            expect((entries[1] as AcpToolCallEntry).parentToolCallId, 'launch');
            expect(answer.parentToolCallId, 'launch');
          }
        },
      );
    }

    test('an accepted URL waits for elicitation/complete', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..request('url-1', 'elicitation/create', {
          'sessionId': key.acpSessionId,
          'mode': 'url',
          'elicitationId': 'oauth-1',
          'url': 'https://auth.example.com/connect',
          'message': 'Connect your account',
        });
      await _pump();
      await manager.acceptElicitation(
        key,
        stateOf(key).pendingElicitations.single.requestKey,
      );
      await _pump();
      expect(agent.responses['url-1']!['result'], {'action': 'accept'});
      expect(stateOf(key).timeline.entries, isEmpty);
      expect(stateOf(key).awaitingElicitations.single.host, 'auth.example.com');

      agent.notify('elicitation/complete', {'elicitationId': 'oauth-1'});
      await _pump();
      expect(stateOf(key).awaitingElicitations, isEmpty);
    });

    test(
      'a request-scoped elicitation shows on every session of the bridge',
      () async {
        final key = await start();
        final fork =
            (await manager.forkSession(key) as AcpSessionLaunchStarted).key;
        final agent = connector.agents[key.bridgeId]!
          ..request('scoped', 'elicitation/create', {
            ..._form,
            'requestId': 99,
          });
        await _pump();
        expect(stateOf(key).pendingElicitations.single.isRequestScoped, isTrue);
        expect(stateOf(fork).pendingElicitations, hasLength(1));

        await manager.declineElicitation(
          fork,
          stateOf(fork).pendingElicitations.single.requestKey,
        );
        await _pump();
        expect(stateOf(key).pendingElicitations, isEmpty);
        expect(stateOf(fork).pendingElicitations, isEmpty);
        expect(agent.responses['scoped']!['result'], {'action': 'decline'});
        expect(stateOf(fork).timeline.entries, isEmpty);
      },
    );

    test('stopping the session cancels its pending elicitation', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!
        ..request('elicit', 'elicitation/create', {
          ..._form,
          'sessionId': key.acpSessionId,
        });
      await _pump();
      await manager.stopSession(key);
      expect(agent.responses['elicit']!['result'], {'action': 'cancel'});
    });

    test('a cancelled prompt request ends the turn without an error', () async {
      final key = await start();
      final agent = connector.agents[key.bridgeId]!;
      final prompt = manager.prompt(key, const [AcpTextContent('hello')]);
      await _pump();
      expect(stateOf(key).promptStatus, AcpPromptStatus.streaming);
      agent.failPrompt(acpRequestCancelledErrorCode);
      final result = await prompt;
      expect(result.stopReason, AcpStopReason.cancelled);
      final state = stateOf(key);
      expect(state.promptStatus, AcpPromptStatus.idle);
      expect(state.error, isNull);
      expect(state.lastStopReason, AcpStopReason.cancelled);
    });
  });
}
