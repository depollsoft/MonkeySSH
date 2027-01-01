import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_active_model.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_model_provider_store.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_side_chat.dart';

import '../../helpers/acp_test_fakes.dart';
import '../../support/fake_acp_session_manager.dart';
import '../../support/memory_settings_service.dart';

class _Connector extends FakeAcpBridgeConnector
    implements AcpSideChatConnector {
  final side = FakeAcpTransport(sessionIdPrefix: 'side-');
  List<String>? sideArgv;

  @override
  Future<AcpClient> openSideChatClient({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
    required String cwd,
    required bool Function() cancelled,
  }) async {
    sideArgv = launchArgv;
    return AcpClient(AcpJsonRpcConnection(transport: side));
  }
}

class _Manager extends AcpSessionManager {
  _Manager({
    required super.connector,
    required super.recentSessions,
    required super.isProUnlocked,
  });

  @override
  Future<AcpPendingHandoffContext?> handoffContext(
    AcpSessionState session,
  ) async => AcpPendingHandoffContext(
    sourceAgentLabel: session.providerLabel,
    note: 'What was said in ${session.key.acpSessionId}',
  );
}

void _say(FakeAcpTransport agent, String text, {String? id}) =>
    agent.notify('session/update', {
      'sessionId': id ?? 'side-1',
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      },
    });

void _state(FakeAcpTransport agent, String state) =>
    agent.notify('session/update', {
      'sessionId': 'side-1',
      'update': {'sessionUpdate': 'state_update', 'state': state},
    });

AcpSideChat _chat(FakeAcpTransport transport, {AcpSessionState? source}) =>
    AcpSideChat(
      currentSource: () => source ?? fakeAcpSession(),
      connect: (_) async =>
          AcpClient(AcpJsonRpcConnection(transport: transport)),
    );

void main() {
  test(
    'opening a side chat keeps the main session and turn on its own bridge',
    () async {
      final connector = _Connector()
        ..isTransportConnectedByBridge['bridge-1'] = true;
      final manager = _Manager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(MemorySettingsService()),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);
      final provider = acpCopilotCliProvider;
      final launch = await manager.startNewSession(
        hostId: 1,
        providerId: provider.id,
        cwd: '/work',
        launchCommandOverride: applyAcpAgentLaunchSettings(
          provider: provider,
          command: AcpLaunchCommand(
            executable: '/bin/copilot',
            arguments: const ['--acp'],
          ),
          startInYoloMode: true,
        ),
      );
      final key = (launch as AcpSessionLaunchStarted).key;
      final parent = connector.transports[key.bridgeId]!;
      manager.prompt(key, const [AcpTextContent('Main task')]).ignore();
      await pumpAcpEventLoop();

      final chat = manager.createSideChat(key);
      final response = chat.ask('Why?', (_) {});
      await pumpAcpEventLoop();
      expect(connector.sideArgv, ['/bin/copilot', '--acp']);
      expect(connector.side.paramsFor('session/new').single['cwd'], '/work');
      expect(
        connector.side.paramsFor('session/prompt').single['sessionId'],
        'side-1',
      );
      expect(
        connector.side.paramsFor('session/prompt').single['prompt'],
        contains(containsPair('text', 'What was said in ${key.acpSessionId}')),
      );
      expect(connector.started, hasLength(1));
      expect(manager.state.selectedKey, key.value);
      expect(
        manager.state.sessions.single.promptStatus,
        AcpPromptStatus.streaming,
      );
      expect(parent.paramsFor('session/prompt'), hasLength(1));
      expect(parent.methods, isNot(contains('session/fork')));

      final stopped = expectLater(
        response,
        throwsA(isA<AcpConnectionClosedException>()),
      );
      manager.setAppLocked(locked: true);
      await stopped;
      expect(connector.side.closed, isTrue);
      expect(connector.side.notifications.single.params['sessionId'], 'side-1');
      expect(parent.methods, isNot(contains('session/cancel')));
      expect(parent.closed, isFalse);
    },
  );

  test(
    'a settings read failure blocks side context before session/new',
    () async {
      final connector = _Connector()
        ..isTransportConnectedByBridge['bridge-1'] = true;
      connector.side.agentCapabilities = {'providers': <String, Object?>{}};
      final settings = MemorySettingsService();
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(MemorySettingsService()),
        modelProviders: AcpModelProviderStore(
          settings,
          SecretEncryptionService.forTesting(),
        ),
        isProUnlocked: () => true,
      );
      addTearDown(manager.dispose);
      final launch = await manager.startNewSession(
        hostId: 1,
        providerId: acpCopilotCliProvider.id,
        cwd: '/work',
      );
      final key = (launch as AcpSessionLaunchStarted).key;
      settings.readError = StateError('unavailable');
      final chat = manager.createSideChat(key);
      await expectLater(
        chat.ask('Why?', (_) {}),
        throwsA(isA<AcpModelProviderException>()),
      );
      expect(connector.side.methods, ['initialize']);
      expect(connector.side.closed, isTrue);
      expect(manager.state.selectedKey, key.value);
    },
  );

  test('tool and thought boundaries separate unlabeled replies without exposing them', () async {
    final agent = FakeAcpTransport(
      sessionIdPrefix: 'side-',
      autoReplyPrompt: true,
      onRequest: (transport, id, method, params) {
        if (method == 'session/prompt') {
          _say(transport, 'First');
          transport.notify('session/update', {
            'sessionId': 'side-1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 'read-1',
              'title': 'hidden tool',
            },
          });
          _say(transport, 'Second');
          transport.notify('session/update', {
            'sessionId': 'side-1',
            'update': {
              'sessionUpdate': 'agent_thought_chunk',
              'content': {'type': 'text', 'text': 'hidden thought'},
            },
          });
          _say(transport, 'Third');
        }
        return false;
      },
    );
    final chat = _chat(agent);
    addTearDown(chat.close);
    final answers = <String>[];
    await chat.ask('Question', answers.add);
    expect(answers, ['First', 'First\n\nSecond', 'First\n\nSecond\n\nThird']);
  });

  test(
    'sends visible context once, filters replies and declines permissions',
    () async {
      AcpMessageEntry entry(int order, AcpMessageRole role, String text) =>
          AcpMessageEntry(
            order: order,
            role: role,
            content: [AcpTextContent(text)],
          );
      final source = fakeAcpSession(
        timeline: AcpTimeline(
          entries: [
            entry(0, AcpMessageRole.user, 'before reset'),
            entry(1, AcpMessageRole.user, '/clear'),
            entry(2, AcpMessageRole.user, 'relevant task'),
            entry(3, AcpMessageRole.thought, 'hidden reasoning'),
            entry(4, AcpMessageRole.agent, 'visible response'),
          ],
          queuedPrompts: [entry(5, AcpMessageRole.user, 'waiting draft')],
        ),
      );
      final agent = FakeAcpTransport(
        sessionIdPrefix: 'side-',
        autoReplyPrompt: true,
        onRequest: (transport, id, method, params) {
          if (method == 'session/prompt') {
            _say(transport, 'unrelated', id: 'other');
            transport.requestPermission('side-1', id: 'approve');
            _say(transport, 'Hel');
            _say(transport, 'lo');
          }
          return false;
        },
      );
      final chat = _chat(agent, source: source);
      addTearDown(chat.close);
      final replies = <String>[];
      await chat.ask('Question', replies.add);
      await chat.ask('Follow up', replies.add);
      expect(replies, ['Hel', 'Hello', 'Hel', 'Hello']);
      expect(agent.paramsFor('session/new'), hasLength(1));
      final prompts = agent.paramsFor('session/prompt');
      final first = prompts.first['prompt'].toString();
      expect(first, contains('relevant task'));
      expect(first, contains('visible response'));
      expect(first, contains('Question'));
      expect(first, isNot(contains('before reset')));
      expect(first, isNot(contains('hidden reasoning')));
      expect(first, isNot(contains('waiting draft')));
      expect(
        prompts.last['prompt'].toString(),
        isNot(contains('relevant task')),
      );
      expect(prompts.last['prompt'].toString(), contains('Follow up'));
      expect(agent.responses['approve']?['result'], {
        'outcome': {'outcome': 'cancelled'},
      });
      expect(agent.clientCapabilities?['terminal'], isNot(true));
      expect(agent.paramsFor('session/new').single['mcpServers'], isEmpty);
    },
  );

  for (final (scenario, nextState) in [
    ('before dispatch', null),
    ('superseded by running', 'running'),
    ('superseded by requires_action', 'requires_action'),
    ('fast completion', null),
  ]) {
    test('v2 idle $scenario', () async {
      final request = Completer<Object>();
      final agent = FakeAcpTransport(
        sessionIdPrefix: 'side-',
        onRequest: (transport, id, method, params) {
          if (method == 'initialize') {
            transport.reply(id, {
              'protocolVersion': 2,
              'info': {'name': 'agent', 'version': '2'},
              'capabilities': <String, Object?>{},
            });
            return true;
          }
          if (method == 'session/prompt') {
            // Still inside transport.write, before the onSent callback.
            if (scenario == 'before dispatch') _state(transport, 'idle');
            request.complete(id);
            return true;
          }
          return false;
        },
      );
      final chat = _chat(agent);
      addTearDown(chat.close);
      final answers = <String>[];
      var done = false;
      final response = chat
          .ask('Question', answers.add)
          .whenComplete(() => done = true);
      final id = await request.future;
      await pumpEventQueue();
      if (scenario == 'fast completion') {
        _say(agent, 'Fast answer');
        _state(agent, 'idle');
        agent.reply(id, {'messageId': 'm'});
        await response;
        expect(answers, ['Fast answer']);
        return;
      }
      if (nextState != null) {
        _state(agent, 'idle');
        _state(agent, nextState);
      }
      _say(agent, 'First');
      agent.reply(id, {'messageId': 'm'});
      await pumpEventQueue();
      expect(done, isFalse);
      _say(agent, ' and last');
      _state(agent, 'idle');
      await response;
      expect(answers.last, 'First and last');
    });
  }

  test('v2 acknowledgement waits for the final replacement and idle', () async {
    final ack = Completer<void>();
    final agent = FakeAcpTransport(
      sessionIdPrefix: 'side-',
      onRequest: (transport, id, method, params) {
        if (method == 'initialize') {
          transport.reply(id, {
            'protocolVersion': 2,
            'info': {'name': 'agent', 'version': '2'},
            'capabilities': <String, Object?>{},
          });
          return true;
        }
        if (method == 'session/prompt') {
          transport.reply(id, {'messageId': 'm'});
          ack.complete();
          return true;
        }
        return false;
      },
    );
    final chat = _chat(agent);
    addTearDown(chat.close);
    final answers = <String>[];
    final response = chat.ask('Question', answers.add);
    await ack.future;
    await pumpAcpEventLoop();
    for (final text in ['Part', 'Final']) {
      agent.notify('session/update', {
        'sessionId': 'side-1',
        'update': {
          'sessionUpdate': 'agent_message',
          'messageId': 'm',
          'content': [
            {'type': 'text', 'text': text},
          ],
        },
      });
    }
    agent.notify('session/update', {
      'sessionId': 'side-1',
      'update': {'sessionUpdate': 'state_update', 'state': 'idle'},
    });
    await response;
    expect(answers, ['Part', 'Final']);
  });

  test(
    'applies the current model only to the side session before asking',
    () async {
      final transport = FakeAcpTransport(
        autoReplyPrompt: true,
        onRequest: (agent, id, method, params) {
          if (method == 'session/new') {
            agent.reply(id, {
              'sessionId': 'side-1',
              'configOptions': [
                {
                  'type': 'select',
                  'id': 'model',
                  'name': 'Model',
                  'currentValue': 'base',
                  'options': [
                    {'name': 'Chosen', 'value': 'chosen'},
                  ],
                },
              ],
            });
            return true;
          }
          if (method == 'session/prompt') _say(agent, 'Answer');
          return false;
        },
      );
      final chat = _chat(
        transport,
        source: fakeAcpSession().copyWith(
          activeModel: const AcpActiveModel(id: 'chosen', label: 'Chosen'),
        ),
      );
      addTearDown(chat.close);
      await chat.ask('Why?', (_) {});
      expect(transport.methods, [
        'initialize',
        'session/new',
        'session/set_config_option',
        'session/prompt',
      ]);
      expect(transport.paramsFor('session/set_config_option').single, {
        'sessionId': 'side-1',
        'configId': 'model',
        'value': 'chosen',
      });
    },
  );

  test(
    'uses the side session’s early config update before prompting',
    () async {
      final agent = FakeAcpTransport(
        autoReplyPrompt: true,
        onRequest: (transport, id, method, params) {
          if (method == 'session/new') {
            for (final sessionId in ['side-1', 'other']) {
              transport.notify('session/update', {
                'sessionId': sessionId,
                'update': {
                  'sessionUpdate': 'config_option_update',
                  'configOptions': [
                    {
                      'type': 'select',
                      'category': 'model',
                      'id': 'model-$sessionId',
                      'currentValue': 'base',
                      'options': [
                        {'value': 'chosen'},
                      ],
                    },
                  ],
                },
              });
            }
            transport.reply(id, {'sessionId': 'side-1'});
            return true;
          }
          if (method == 'session/prompt') _say(transport, 'Answer');
          return false;
        },
      );
      final chat = _chat(
        agent,
        source: fakeAcpSession().copyWith(
          activeModel: const AcpActiveModel(id: 'chosen', label: 'Chosen'),
        ),
      );
      addTearDown(chat.close);
      await chat.ask('Why?', (_) {});
      expect(agent.methods, [
        'initialize',
        'session/new',
        'session/set_config_option',
        'session/prompt',
      ]);
      expect(
        agent.paramsFor('session/set_config_option').single['configId'],
        'model-side-1',
      );
    },
  );

  test('a setup-time legacy model update avoids a redundant switch', () async {
    final agent = FakeAcpTransport(
      autoReplyPrompt: true,
      onRequest: (transport, id, method, params) {
        if (method == 'session/new') {
          transport
            ..notify('session/update', {
              'sessionId': 'side-1',
              'update': {
                'sessionUpdate': 'current_model_update',
                'currentModelId': 'chosen',
              },
            })
            ..reply(id, {
              'sessionId': 'side-1',
              'models': {
                'currentModelId': 'base',
                'availableModels': [
                  {'modelId': 'chosen'},
                ],
              },
            });
          return true;
        }
        if (method == 'session/prompt') _say(transport, 'Answer');
        return false;
      },
    );
    final chat = _chat(
      agent,
      source: fakeAcpSession().copyWith(
        activeModel: const AcpActiveModel(id: 'chosen', label: 'Chosen'),
      ),
    );
    addTearDown(chat.close);
    await chat.ask('Why?', (_) {});
    expect(agent.methods, ['initialize', 'session/new', 'session/prompt']);
  });

  test(
    'a rejected provider setting prevents disclosure of the conversation',
    () async {
      final agent = FakeAcpTransport();
      final chat = AcpSideChat(
        currentSource: fakeAcpSession,
        connect: (_) async => AcpClient(AcpJsonRpcConnection(transport: agent)),
        applyProviders: (_) async => 1,
      );
      await expectLater(
        chat.ask('Why?', (_) {}),
        throwsA(isA<AcpModelProviderException>()),
      );
      expect(agent.methods, ['initialize']);
      expect(agent.closed, isTrue);
    },
  );

  test(
    'an independent agent may use the same session id as the parent',
    () async {
      final agent = FakeAcpTransport(
        autoReplyPrompt: true,
        onRequest: (transport, id, method, params) {
          if (method == 'session/prompt') {
            _say(transport, 'Isolated answer', id: fakeAcpKey().acpSessionId);
          }
          return false;
        },
      );
      final chat = _chat(agent);
      addTearDown(chat.close);
      final answers = <String>[];
      await chat.ask('Question', answers.add);
      expect(answers, ['Isolated answer']);
      expect(
        agent.paramsFor('session/prompt').single['sessionId'],
        fakeAcpKey().acpSessionId,
      );
    },
  );

  test(
    'a cancelled reply with partial text does not count as answered',
    () async {
      final agent = FakeAcpTransport(
        sessionIdPrefix: 'side-',
        onRequest: (transport, id, method, params) {
          if (method != 'session/prompt') return false;
          _say(transport, 'Partial');
          transport.reply(id, {'stopReason': 'cancelled'});
          return true;
        },
      );
      final chat = _chat(agent);
      final answers = <String>[];
      await expectLater(
        chat.ask('Why?', answers.add),
        throwsA(isA<AcpConnectionClosedException>()),
      );
      expect(answers, ['Partial']);
      expect(agent.closed, isTrue);
    },
  );

  test('an empty session id is never prompted or cancelled', () async {
    final agent = FakeAcpTransport(
      onRequest: (transport, id, method, params) {
        if (method != 'session/new') return false;
        transport.reply(id, {'sessionId': '  '});
        return true;
      },
    );
    final chat = _chat(agent);
    await expectLater(
      chat.ask('Question', (_) {}),
      throwsA(isA<AcpProtocolException>()),
    );
    expect(agent.methods, ['initialize', 'session/new']);
    expect(agent.closed, isTrue);
  });

  test(
    'closing during SSH setup releases a late client without using it',
    () async {
      final connect = Completer<AcpClient>();
      final agent = FakeAcpTransport();
      final chat = AcpSideChat(
        currentSource: fakeAcpSession,
        connect: (_) => connect.future,
      );
      final response = chat.ask('Question', (_) {});
      await chat.close();
      connect.complete(AcpClient(AcpJsonRpcConnection(transport: agent)));
      await expectLater(response, throwsA(isA<AcpConnectionClosedException>()));
      expect(agent.closed, isTrue);
      expect(agent.methods, isEmpty);
    },
  );
}
