// ignore_for_file: public_member_api_docs

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/services/acp_handoff_service.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

typedef _Prompt = ({FakeAcpTransport wire, Object id, String text});

class _Agents implements AcpHandoffAgents {
  List<AcpHandoffAgent> agents = const [
    AcpHandoffAgent(
      id: 'codex',
      providerId: AcpBuiltinProviderIds.codex,
      label: 'Codex',
      aliases: ['codex-cli'],
    ),
    AcpHandoffAgent(
      id: 'claude',
      providerId: AcpBuiltinProviderIds.claudeAgent,
      label: 'Claude Agent',
    ),
  ];
  String? problem;
  bool yolo = false;

  @override
  Future<List<AcpHandoffAgent>> list(int hostId) async => agents;

  @override
  Future<AcpHandoffLaunch> resolve(int hostId, AcpHandoffAgent agent) async =>
      problem == null
      ? AcpHandoffLaunch.ready(autoApprovePermissions: yolo)
      : AcpHandoffLaunch.unavailable(problem!);
}

Future<void> _pump() => pumpAcpEventLoop();

/// Registers tests for the agent handoff service.
void registerDomainServicesAcpHandoffServiceTests() {
  group('acp_handoff_service', () {
    late AppDatabase database;
    late FakeAcpBridgeConnector connector;
    late AcpSessionManager manager;
    late _Agents agents;
    late List<_Prompt> prompts;
    late Set<String> expiredCalls;
    var enabled = true;
    var callCounter = 0;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      prompts = [];
      expiredCalls = {};
      enabled = true;
      callCounter = 0;
      agents = _Agents();
      connector = FakeAcpBridgeConnector(
        supportsAgentHandoff: true,
        transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
          onRequest: (wire, id, method, params) {
            if (method == kAcpHandoffAckMethod) {
              // The bridge says whether the call is still waiting.
              wire.reply(id, {
                'pending': !expiredCalls.contains(params['callId']),
              });
              return true;
            }
            if (method != 'session/prompt') return false;
            final blocks = (params['prompt']! as List).cast<Map>();
            prompts.add((
              wire: wire,
              id: id,
              text: blocks.map((block) => block['text']).join(),
            ));
            return true;
          },
        ),
      );
      manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(SettingsService(database)),
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      final service = AcpHandoffService(
        manager: manager,
        agents: agents,
        isEnabled: () => enabled,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(() async {
        await service.dispose();
        await manager.dispose();
        await database.close();
      });
    });

    Future<AcpSessionKey> startParent() async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
      );
      await _pump();
      return (result as AcpSessionLaunchStarted).key;
    }

    Map<String, Object?>? handoffServer(FakeAcpTransport wire) {
      final servers =
          (wire.paramsFor('session/new').single['mcpServers']! as List)
              .cast<Map>();
      return servers
          .where((server) => server['command'] == kAcpHandoffMarkerCommand)
          .firstOrNull
          ?.cast<String, Object?>();
    }

    /// Relays a tool call the way the bridge does and returns its answer.
    Future<({String text, bool isError})> call(
      AcpSessionKey parent,
      String tool,
      Map<String, Object?> arguments, {
      String? scope,
      String? callId,
    }) async {
      final wire = connector.transports[parent.bridgeId]!;
      final id = callId ?? 'call-${++callCounter}';
      wire.notify(kAcpHandoffCallMethod, {
        'callId': id,
        'scope': scope ?? (handoffServer(wire)!['args']! as List).single,
        'tool': tool,
        'arguments': arguments,
      });
      Map<String, Object?>? answer() => wire.notifications
          .where(
            (notification) =>
                notification.method == kAcpHandoffResultMethod &&
                notification.params['callId'] == id,
          )
          .firstOrNull
          ?.params;
      for (var attempt = 0; attempt < 50 && answer() == null; attempt++) {
        await _pump();
      }
      final params = answer();
      expect(params, isNotNull, reason: 'no answer for $tool');
      expect(
        wire
            .paramsFor(kAcpHandoffAckMethod)
            .where((claim) => claim['callId'] == id),
        hasLength(1),
      );
      return (
        text: params!['text']! as String,
        isError: params['isError'] == true,
      );
    }

    /// Ends the agent's turn for [prompt] after it says [message].
    Future<void> finish(
      _Prompt prompt,
      String message, {
      String stopReason = 'end_turn',
    }) async {
      final sessionId =
          prompt.wire.paramsFor('session/prompt').last['sessionId']! as String;
      prompt.wire
        ..notify('session/update', {
          'sessionId': sessionId,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': message},
          },
        })
        ..reply(prompt.id, {'stopReason': stopReason});
      await _pump();
      await _pump();
    }

    test(
      'a session gets the handoff tools only while the setting is on',
      () async {
        final on = await startParent();
        final server = handoffServer(connector.transports[on.bridgeId]!);
        expect(server, isNotNull);
        expect(server!['name'], kAcpHandoffServerName);
        expect((server['args']! as List).single, matches(r'^[0-9a-f]{32}$'));

        enabled = false;
        final off = await startParent();
        expect(handoffServer(connector.transports[off.bridgeId]!), isNull);
        // An agent that still has the tools from earlier is told they are off.
        final answer = await call(on, 'list_agents', const {});
        expect(answer.isError, isTrue);
        expect(answer.text, contains('turned off'));
      },
    );

    test(
      'a handed-off task opens a background chat and wakes its parent',
      () async {
        final parent = await startParent();
        final started = await call(parent, 'delegate_task', {
          'agent': 'Codex',
          'task': 'Review the diff\nand report problems.',
        });
        expect(started.isError, isFalse);
        expect(started.text, contains('Started task t1 with Codex'));

        expect(connector.started, hasLength(2));
        expect(connector.started.last.providerId, AcpBuiltinProviderIds.codex);
        expect(connector.started.last.cwd, '/repo');
        final childBridge = connector.availableBridges.last;
        expect(connector.backgroundBridges, {childBridge});
        final childWire = connector.transports[childBridge]!;
        // The task's own agent cannot hand off again.
        expect(handoffServer(childWire), isNull);
        expect(prompts.single.wire, same(childWire));
        expect(prompts.single.text, 'Review the diff\nand report problems.');

        final listed = await call(parent, 'list_agents', const {});
        expect(listed.text, contains('- codex: Codex'));
        expect(
          listed.text,
          contains('t1 (Codex, "Review the diff"): still working'),
        );
        final status = await call(parent, 'task_status', {'task_id': 't1'});
        expect(status.text, contains('still working'));

        await finish(prompts.single, 'Two problems found.');
        expect(prompts, hasLength(2));
        expect(prompts.last.wire, same(connector.transports[parent.bridgeId]));
        expect(
          prompts.last.text,
          contains('Codex finished handed-off task t1'),
        );
        expect(prompts.last.text, contains('Two problems found.'));
      },
    );

    test('a call that waits returns the result and sends no message', () async {
      final parent = await startParent();
      final pending = call(parent, 'delegate_task', {
        'agent': 'codex-cli',
        'task': 'Say hello',
        'title': 'Greeting',
        'wait_seconds': 30,
      });
      for (var attempt = 0; attempt < 50 && prompts.isEmpty; attempt++) {
        await _pump();
      }
      await finish(prompts.single, 'Hello.');
      final answer = await pending;
      expect(answer.isError, isFalse);
      expect(answer.text, contains('Codex finished'));
      expect(answer.text, contains('Hello.'));
      expect(prompts, hasLength(1));

      // The same chat takes a follow-up, and its answer comes back the same way.
      final followUp = call(parent, 'task_send', {
        'task_id': 't1',
        'message': 'Say it again',
        'wait_seconds': 30,
      });
      for (var attempt = 0; attempt < 50 && prompts.length < 2; attempt++) {
        await _pump();
      }
      expect(prompts.last.text, 'Say it again');
      expect(prompts.last.wire, same(prompts.first.wire));
      await finish(prompts.last, 'Hello again.');
      expect((await followUp).text, contains('Hello again.'));
      expect(prompts, hasLength(2));
    });

    test('a result read with task_status is not sent again', () async {
      final parent = await startParent();
      await call(parent, 'delegate_task', {'agent': 'codex', 'task': 'Check'});
      final waiting = call(parent, 'task_status', {
        'task_id': 't1',
        'wait_seconds': 30,
      });
      await _pump();
      await finish(prompts.single, 'All good.');
      expect((await waiting).text, contains('All good.'));
      expect(prompts, hasLength(1));
      // It stays readable.
      final again = await call(parent, 'task_status', {'task_id': 't1'});
      expect(again.text, contains('All good.'));
    });

    test('a stopped task says so and needs no message', () async {
      final parent = await startParent();
      await call(parent, 'delegate_task', {
        'agent': 'codex',
        'task': 'Long job',
      });
      final busy = await call(parent, 'task_send', {
        'task_id': 't1',
        'message': 'More',
      });
      expect(busy.isError, isTrue);
      expect(busy.text, contains('still working'));

      final cancelled = await call(parent, 'task_cancel', {'task_id': 't1'});
      expect(cancelled.text, contains('Asked Codex to stop task t1'));
      expect(prompts.single.wire.methods, contains('session/cancel'));
      await finish(prompts.single, 'Partial.', stopReason: 'cancelled');
      expect(prompts, hasLength(1));
      final status = await call(parent, 'task_status', {'task_id': 't1'});
      expect(status.text, contains('was stopped'));
      expect(status.text, contains('Partial.'));
    });

    test('a task whose chat fails tells its parent', () async {
      final parent = await startParent();
      await call(parent, 'delegate_task', {'agent': 'codex', 'task': 'Job'});
      prompts.single.wire.replyError(prompts.single.id, -32000, 'boom');
      await _pump();
      await _pump();
      expect(prompts, hasLength(2));
      expect(prompts.last.text, contains('did not finish'));
    });

    test('calls that cannot start a task explain why', () async {
      final parent = await startParent();
      final unknown = await call(parent, 'delegate_task', {
        'agent': 'gemini',
        'task': 'x',
      });
      expect(unknown.isError, isTrue);
      expect(unknown.text, contains('Available: codex, claude'));

      agents.problem = 'Codex needs the user to sign in.';
      final unavailable = await call(parent, 'delegate_task', {
        'agent': 'codex',
        'task': 'x',
      });
      expect(unavailable.isError, isTrue);
      expect(unavailable.text, 'Codex needs the user to sign in.');

      final missing = await call(parent, 'delegate_task', {'agent': 'codex'});
      expect(missing.text, contains('`task` is required'));
      final noTask = await call(parent, 'task_status', {'task_id': 't9'});
      expect(noTask.isError, isTrue);
      expect(connector.started, hasLength(1));
    });

    test('a call the bridge gave up on is not carried out', () async {
      final parent = await startParent();
      final wire = connector.transports[parent.bridgeId]!;
      expiredCalls.add('late');
      wire.notify(kAcpHandoffCallMethod, {
        'callId': 'late',
        'scope': (handoffServer(wire)!['args']! as List).single,
        'tool': 'delegate_task',
        'arguments': {'agent': 'codex', 'task': 'Too late'},
      });
      for (var attempt = 0; attempt < 5; attempt++) {
        await _pump();
      }
      expect(wire.paramsFor(kAcpHandoffAckMethod), hasLength(1));
      expect(connector.started, hasLength(1));
      expect(
        wire.notifications.where(
          (notification) => notification.method == kAcpHandoffResultMethod,
        ),
        isEmpty,
      );
    });

    test('a task belongs to the conversation that started it', () async {
      final first = await startParent();
      final second = await startParent();
      await call(first, 'delegate_task', {'agent': 'codex', 'task': 'Mine'});
      final other = await call(second, 'task_status', {'task_id': 't1'});
      expect(other.isError, isTrue);
      expect(other.text, contains('No such task'));
    });

    test(
      'a repeated call runs once, and an unknown scope reaches the session',
      () async {
        final parent = await startParent();
        final wire = connector.transports[parent.bridgeId]!;
        for (var repeat = 0; repeat < 3; repeat++) {
          wire.notify(kAcpHandoffCallMethod, {
            'callId': 'same',
            'scope': 'scope-from-an-earlier-app-run',
            'tool': 'delegate_task',
            'arguments': {'agent': 'codex', 'task': 'Once'},
          });
        }
        for (var attempt = 0; attempt < 50 && prompts.isEmpty; attempt++) {
          await _pump();
        }
        await _pump();
        expect(connector.started, hasLength(2));
        expect(
          wire.notifications.where(
            (notification) => notification.method == kAcpHandoffResultMethod,
          ),
          hasLength(1),
        );
      },
    );

    test('the host\'s auto-approve setting carries over to the task', () async {
      final parent = await startParent();
      agents.yolo = true;
      await call(parent, 'delegate_task', {'agent': 'codex', 'task': 'Go'});
      final child = manager.state.sessions.last;
      expect(child.key.bridgeId, isNot(parent.bridgeId));
      expect(child.autoApprovePermissions, isTrue);
      expect(prompts.single.text, 'Go');
    });
  });
}
