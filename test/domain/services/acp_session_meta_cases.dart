// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_initial_config_options.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_session_status_lookup.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

/// The config options the fake agents list, in their order.
const _listedOptions = <Map<String, Object?>>[
  {
    'id': 'model',
    'name': 'Model',
    'category': 'model',
    'type': 'select',
    'currentValue': 'sonnet',
    'options': [
      {'value': 'sonnet', 'name': 'Sonnet'},
      {'value': 'opus', 'name': 'Opus'},
    ],
  },
  {
    'id': 'effort',
    'name': 'Effort',
    'category': 'thought',
    'type': 'select',
    'currentValue': 'medium',
    'options': [
      {'value': 'medium', 'name': 'Medium'},
      {'value': 'high', 'name': 'High'},
    ],
  },
  {'id': 'fast', 'name': 'Fast mode', 'type': 'boolean', 'currentValue': false},
];

List<AcpSessionConfigOption> _parsedOptions(
  List<Map<String, Object?>> options,
) => [for (final option in options) AcpSessionConfigOption.fromJson(option)];

/// An agent that answers the unstable session methods through [onRequest].
FakeAcpBridgeConnector _connector({
  bool title = false,
  bool status = false,
  bool options = false,
  FutureOr<bool> Function(
    FakeAcpTransport transport,
    Object id,
    String method,
    Map<String, Object?> params,
  )?
  onRequest,
}) => FakeAcpBridgeConnector(
  workingDirectoryResolver: (_, cwd, {required trustAbsolute}) async =>
      cwd == '~' ? '/home/test' : cwd,
  transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
    agentCapabilities: <String, Object?>{
      'loadSession': true,
      'sessionCapabilities': <String, Object?>{
        if (title) 'title': <String, Object?>{},
        if (status) 'status': <String, Object?>{},
        if (options) 'options': <String, Object?>{},
      },
    },
    onRequest: onRequest,
  ),
);

/// Registers tests for session titles, status and pre-session options.
void registerDomainServicesAcpSessionMetaTests() {
  group('acp session meta', () {
    late AppDatabase database;
    late AcpRecentSessionsService recents;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      recents = AcpRecentSessionsService(SettingsService(database));
    });

    tearDown(() async {
      await database.close();
    });

    AcpSessionManager build(FakeAcpBridgeConnector connector) {
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recents,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(manager.dispose);
      return manager;
    }

    Future<AcpSessionKey> start(
      AcpSessionManager manager, {
      String providerId = AcpBuiltinProviderIds.claudeAgent,
      AcpSessionWorkspaceOptions? workspace,
    }) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: providerId,
        cwd: '/repo',
        workspace: workspace,
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    group('rename', () {
      test('stores and saves the title the agent returns', () async {
        final connector = _connector(
          title: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/set_title') return false;
            // The agent tidies the title, as claude-agent-acp collapses
            // whitespace.
            transport.reply(id, {'title': 'Investigate OAuth timeout'});
            return true;
          },
        );
        final manager = build(connector);
        final key = await start(manager);

        final error = await manager.renameSession(
          key,
          '  Investigate   OAuth timeout ',
        );

        expect(error, isNull);
        final wire = connector.transports[key.bridgeId]!;
        expect(wire.paramsFor('session/set_title').single, {
          'sessionId': key.acpSessionId,
          'title': 'Investigate   OAuth timeout',
        });
        expect(
          manager.state.byKeyValue(key.value)!.title,
          'Investigate OAuth timeout',
        );
        final saved = (await recents.list()).singleWhere(
          (recent) => recent.key == key,
        );
        expect(saved.title, 'Investigate OAuth timeout');
      });

      test('keeps the old title and explains a refused one', () async {
        final connector = _connector(
          title: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/set_title') return false;
            transport.replyError(id, -32602, 'Title is too long for Codex.');
            return true;
          },
        );
        final manager = build(connector);
        final key = await start(manager);

        final error = await manager.renameSession(key, 'New name');

        expect(error, isNotNull);
        expect(error!.message, contains('Title is too long for Codex.'));
        expect(manager.state.byKeyValue(key.value)!.title, isNull);
        final saved = (await recents.list()).singleWhere(
          (recent) => recent.key == key,
        );
        expect(saved.title, isNull);
      });

      test('never asks an agent without the title capability', () async {
        final connector = _connector();
        final manager = build(connector);
        final key = await start(manager);

        final error = await manager.renameSession(key, 'New name');

        expect(error?.kind, AcpSessionErrorKind.unsupportedCapability);
        expect(
          connector.transports[key.bridgeId]!.methods,
          isNot(contains('session/set_title')),
        );
      });
    });

    group('status', () {
      test('maps open, saved, unknown values and unknown sessions', () async {
        final connector = _connector(
          status: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/status') return false;
            switch (params['sessionId']) {
              case 'held':
                transport.reply(id, {'status': 'open'});
              case 'stored':
                transport.reply(id, {'status': 'saved'});
              case 'future':
                transport.reply(id, {'status': 'running'});
              default:
                transport.replyError(id, -32002, 'Resource not found');
            }
            return true;
          },
        );
        final manager = build(connector);
        final key = await start(manager);

        Future<AcpSessionStatus?> ask(String id) => manager.sessionStatus(
          hostId: 1,
          bridgeId: key.bridgeId,
          acpSessionId: id,
        );

        expect(await ask('held'), AcpSessionStatus.open);
        expect(await ask('stored'), AcpSessionStatus.saved);
        // A value the app does not know means saved, never open.
        expect(await ask('future'), AcpSessionStatus.saved);
        expect(await ask('gone'), isNull);
        // A bridge this app is not attached to is not asked.
        expect(
          await manager.sessionStatus(
            hostId: 1,
            bridgeId: 'elsewhere',
            acpSessionId: 'held',
          ),
          isNull,
        );
        expect(
          connector.transports[key.bridgeId]!.paramsFor('session/status'),
          hasLength(4),
        );
      });

      test('never asks an agent without the status capability', () async {
        final connector = _connector();
        final manager = build(connector);
        final key = await start(manager);

        final status = await manager.sessionStatus(
          hostId: 1,
          bridgeId: key.bridgeId,
          acpSessionId: 'other',
        );

        expect(status, isNull);
        expect(
          connector.transports[key.bridgeId]!.methods,
          isNot(contains('session/status')),
        );
      });

      test('a lookup asks each id once, a few at a time, and drops released '
          'ones', () async {
        final pending = <String, Completer<AcpSessionStatus?>>{};
        var running = 0;
        var mostRunning = 0;
        final asked = <String>[];
        final lookup = AcpSessionStatusLookup((id) async {
          asked.add(id);
          running++;
          mostRunning = running > mostRunning ? running : mostRunning;
          final completer = pending[id] = Completer<AcpSessionStatus?>();
          try {
            return await completer.future;
          } finally {
            running--;
          }
        });
        addTearDown(lookup.dispose);
        var notified = 0;
        lookup.addListener(() => notified++);

        for (final id in ['a', 'b', 'c', 'd', 'a', 'b']) {
          lookup.request(id);
        }
        lookup.release('d');
        await pumpAcpEventLoop();
        expect(asked, ['a', 'b']);

        pending['a']!.complete(AcpSessionStatus.open);
        pending['b']!.complete(AcpSessionStatus.saved);
        await pumpAcpEventLoop();
        expect(asked, ['a', 'b', 'c']);
        expect(lookup.isOpen('a'), isTrue);
        expect(lookup.isOpen('b'), isFalse);
        expect(notified, 1);

        pending['c']!.completeError(StateError('closed'));
        await pumpAcpEventLoop();
        expect(lookup.isAnswered('c'), isTrue);
        expect(lookup.isOpen('c'), isFalse);

        // Answers are kept for as long as the list is open.
        lookup
          ..request('a')
          ..request('c');
        await pumpAcpEventLoop();
        expect(asked, ['a', 'b', 'c']);
        expect(mostRunning, 2);
      });
    });

    group('options before a session exists', () {
      test(
        'are read from a running agent of the provider, or not at all',
        () async {
          final connector = _connector(
            options: true,
            onRequest: (transport, id, method, params) {
              if (method != 'session/options') return false;
              transport.reply(id, {'configOptions': _listedOptions});
              return true;
            },
          );
          final manager = build(connector);

          expect(
            await manager.newSessionOptions(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.claudeAgent,
              cwd: '~',
            ),
            isNull,
          );
          expect(connector.transportList, isEmpty);

          final key = await start(manager);
          expect(
            await manager.newSessionOptions(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.codex,
              cwd: '~',
            ),
            isNull,
          );
          final options = await manager.newSessionOptions(
            hostId: 1,
            providerId: AcpBuiltinProviderIds.claudeAgent,
            cwd: '~',
          );

          expect(options!.configOptions.map((option) => option.id), [
            'model',
            'effort',
            'fast',
          ]);
          expect(
            connector.transports[key.bridgeId]!.paramsFor('session/options'),
            [
              {'cwd': '/home/test'},
            ],
          );
        },
      );

      test('picks go out on session/new in the listed order, and ignored ones '
          'are reported', () async {
        final connector = _connector(
          options: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/new') return false;
            // The agent took the model but not fast mode.
            transport.reply(id, {
              'sessionId': 'session-1',
              'configOptions': [
                {..._listedOptions[0], 'currentValue': 'opus'},
                _listedOptions[1],
                _listedOptions[2],
              ],
            });
            return true;
          },
        );
        final manager = build(connector);
        final picks = acpInitialConfigOptionPicks(
          _parsedOptions(_listedOptions),
          // Picked out of order; effort is left at its default.
          {'fast': true, 'effort': 'medium', 'model': 'opus'},
        );

        final key = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(initialConfigOptions: picks),
        );

        final sent = connector.transports[key.bridgeId]!
            .paramsFor('session/new')
            .single;
        expect(sent['configOptions'], [
          {'configId': 'model', 'value': 'opus'},
          {'configId': 'fast', 'type': 'boolean', 'value': true},
        ]);
        final session = manager.state.byKeyValue(key.value)!;
        expect(
          session.warning?.message,
          'The agent didn’t apply your Fast mode choice and kept its own.',
        );
        final model = session.configOptions.first as AcpSelectConfigOption;
        expect(model.currentValue, 'opus');
      });

      test('are never sent to an agent that does not take them', () async {
        final connector = _connector();
        final manager = build(connector);

        final key = await start(
          manager,
          workspace: AcpSessionWorkspaceOptions(
            initialConfigOptions: const {'model': 'opus'},
          ),
        );

        final sent = connector.transports[key.bridgeId]!
            .paramsFor('session/new')
            .single;
        expect(sent.containsKey('configOptions'), isFalse);
        expect(
          manager.state.byKeyValue(key.value)!.warning?.message,
          'The agent didn’t apply your model choice and kept its own.',
        );
      });

      test('picks keep only changed values, in the listed order', () {
        final listed = _parsedOptions(_listedOptions);
        expect(
          acpInitialConfigOptionPicks(listed, {
            'fast': true,
            'unknown': 'x',
            'model': 'sonnet',
            'effort': 'high',
          }).entries.map((entry) => (entry.key, entry.value)),
          [('effort', 'high'), ('fast', true)],
        );
        // A value of the wrong type is dropped.
        expect(acpInitialConfigOptionPicks(listed, {'fast': 'yes'}), isEmpty);
        expect(
          acpIgnoredInitialConfigOptions(
            {'model': 'opus', 'effort': 'high', 'gone': 'x'},
            [
              AcpSessionConfigOption.fromJson({
                ..._listedOptions[0],
                'currentValue': 'opus',
              }),
              listed[1],
            ],
          ),
          ['effort', 'gone'],
        );
        expect(
          acpIgnoredInitialConfigNotice(['model', 'effort', 'gone'], listed),
          'The agent didn’t apply your Model, Effort and gone choices and '
          'kept its own.',
        );
        expect(acpIgnoredInitialConfigNotice(const [], listed), isNull);
      });
    });
  });
}
