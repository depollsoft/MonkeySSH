// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_initial_config_options.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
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
  bool archive = false,
  bool list = false,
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
        if (list || archive) 'list': <String, Object?>{},
        if (archive) 'archive': <String, Object?>{},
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

      test('early invalidation pumps queued requests and preserves replacement '
          'requests during in-flight queries', () async {
        final pending = <String, List<Completer<AcpSessionStatus?>>>{};
        final asked = <String>[];
        final lookup = AcpSessionStatusLookup((id) {
          asked.add(id);
          final completer = Completer<AcpSessionStatus?>();
          pending.putIfAbsent(id, () => []).add(completer);
          return completer.future;
        }, maxConcurrent: 1);
        addTearDown(lookup.dispose);

        // Invalidate 'a' before its initial yield completes: 'b' must still
        // be dispatched once 'a' exits early.
        lookup
          ..request('a')
          ..request('b')
          ..invalidate('a');
        await pumpAcpEventLoop();
        expect(asked, ['b']);
        pending['b']!.single.complete(AcpSessionStatus.open);
        await pumpAcpEventLoop();
        expect(lookup.isOpen('b'), isTrue);

        // Request 'c', invalidate while in flight, then request 'c' again
        // (e.g. archive followed by unarchive before the first query returns).
        // The stale reply is discarded and the replacement query runs next.
        lookup.request('c');
        await pumpAcpEventLoop();
        expect(asked, ['b', 'c']);
        lookup
          ..invalidate('c')
          ..request('c');
        pending['c']!.first.complete(AcpSessionStatus.saved);
        await pumpAcpEventLoop();
        expect(asked, ['b', 'c', 'c']);
        expect(lookup.isAnswered('c'), isFalse);

        pending['c']!.last.complete(AcpSessionStatus.open);
        await pumpAcpEventLoop();
        expect(lookup.isOpen('c'), isTrue);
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

    group('session archiving', () {
      test('gates listStoredSessions archived filter on capability', () async {
        final unsupportedConnector = _connector(
          list: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/list') return false;
            transport.reply(id, {
              'sessions': [
                {'sessionId': 's1', 'cwd': '/repo', 'title': 'Active'},
              ],
            });
            return true;
          },
        );
        final unsupported = build(unsupportedConnector);
        final uKey = await start(unsupported);
        expect(
          await unsupported.listStoredSessions(
            uKey,
            max: 10,
            archived: AcpSessionArchiveFilter.only,
          ),
          isEmpty,
        );
        expect(
          unsupportedConnector.transports[uKey.bridgeId]!.paramsFor(
            'session/list',
          ),
          isEmpty,
        );
        final listed = await unsupported.listStoredSessions(
          uKey,
          max: 10,
          archived: AcpSessionArchiveFilter.include,
        );
        expect(listed.single.sessionId, 's1');
        expect(
          unsupportedConnector.transports[uKey.bridgeId]!
              .paramsFor('session/list')
              .single
              .containsKey('archived'),
          isFalse,
        );

        final archiveConnector = _connector(
          archive: true,
          onRequest: (transport, id, method, params) {
            if (method != 'session/list') return false;
            transport.reply(id, {
              'sessions': [
                {
                  'sessionId': 'arch-1',
                  'cwd': '/repo',
                  'title': 'Old',
                  'archived': true,
                },
              ],
            });
            return true;
          },
        );
        final manager = build(archiveConnector);
        final key = await start(manager);
        final archived = await manager.listStoredSessions(
          key,
          max: 10,
          archived: AcpSessionArchiveFilter.only,
        );
        expect(archived.single.archived, isTrue);
        expect(
          archiveConnector.transports[key.bridgeId]!
              .paramsFor('session/list')
              .single['archived'],
          'only',
        );
      });

      test('archiveSession sends session/archive, closes locally, and removes '
          'all matching recents across bridge keys', () async {
        final connector = _connector(archive: true);
        final manager = build(connector);
        final key = await start(manager);
        // Record a second recent for the same conversation on another bridge.
        final otherBridgeRecent = AcpRecentSessionRef(
          hostId: key.hostId,
          providerId: key.providerId,
          bridgeId: 'other-bridge-99',
          acpSessionId: key.acpSessionId,
          cwd: '/repo',
          createdAt: DateTime.utc(2026, 11),
          lastActivityAt: DateTime.utc(2026, 11, 2),
        );
        await recents.record(otherBridgeRecent);
        expect(
          (await recents.list()).map((r) => r.key),
          containsAll([key, otherBridgeRecent.key]),
        );

        await manager.archiveSession(key);

        final transport = connector.transports[key.bridgeId]!;
        expect(transport.paramsFor('session/archive'), [
          {'sessionId': key.acpSessionId},
        ]);
        expect(manager.state.byKeyValue(key.value), isNull);
        expect(connector.stoppedBridges, contains(key.bridgeId));
        expect(await recents.list(), isEmpty);
      });

      test('archiveSession fails cleanly without mutating recents when '
          'untracked', () async {
        final connector = _connector(archive: true);
        final manager = build(connector);
        final untrackedKey = AcpSessionKey.of(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          bridgeId: 'missing-bridge',
          acpSessionId: 'untracked-1',
        );
        await recents.record(
          AcpRecentSessionRef(
            hostId: untrackedKey.hostId,
            providerId: untrackedKey.providerId,
            bridgeId: untrackedKey.bridgeId,
            acpSessionId: untrackedKey.acpSessionId,
            cwd: '/repo',
            createdAt: DateTime.utc(2026, 11),
            lastActivityAt: DateTime.utc(2026, 11, 2),
          ),
        );

        await expectLater(
          manager.archiveSession(untrackedKey),
          throwsA(isA<StateError>()),
        );
        expect((await recents.list()).map((r) => r.key), [untrackedKey]);
      });

      test('archiveRemoteSession scopes bridge stop to the originating bridge '
          'when two bridges reuse a session id', () async {
        final connector = _connector(
          archive: true,
          onRequest: (transport, id, method, params) {
            if (method == 'session/new') {
              transport.reply(id, {'sessionId': 'shared-id'});
              return true;
            }
            return false;
          },
        );
        final manager = build(connector);
        final key1 = await start(manager);
        final key2 = await start(manager);
        expect(key1.bridgeId, isNot(key2.bridgeId));
        expect(key1.acpSessionId, 'shared-id');
        expect(key2.acpSessionId, 'shared-id');

        expect(await manager.archiveRemoteSession(key1, 'shared-id'), isNull);

        expect(manager.state.byKeyValue(key1.value), isNull);
        expect(manager.state.byKeyValue(key2.value), isNotNull);
        expect(connector.stoppedBridges, contains(key1.bridgeId));
        expect(connector.stoppedBridges, isNot(contains(key2.bridgeId)));
        expect((await recents.list()).map((r) => r.key), [key2]);
      });

      test('page cache invalidation runs only after confirmed archive or '
          'unarchive-before-resume', () async {
        final oversizedSessions = [
          for (var i = 0; i < 300; i++)
            {
              'sessionId': 'sess-$i',
              'cwd': '/repo',
              'title': 'Session $i',
              'archived': i == 281,
            },
        ];
        var failArchive = true;
        final connector = _connector(
          archive: true,
          onRequest: (transport, id, method, params) {
            if (method == 'session/list') {
              transport.reply(id, {'sessions': oversizedSessions});
              return true;
            }
            if (method == 'session/archive' && failArchive) {
              failArchive = false;
              transport.replyError(id, -32000, 'Transient error');
              return true;
            }
            return false;
          },
        );
        final manager = build(connector);
        final key = await start(manager);

        // Failed archive must NOT evict sess-280 from cached continuations.
        final page1 = await manager.listStoredSessionsPage(key, cwd: '/repo');
        expect(page1.sessions, hasLength(256));
        expect(page1.nextCursor, isNotNull);
        expect(await manager.archiveRemoteSession(key, 'sess-280'), isNotNull);
        final page2AfterFail = await manager.listStoredSessionsPage(
          key,
          cwd: '/repo',
          cursor: page1.nextCursor,
        );
        expect(
          page2AfterFail.sessions.map((s) => s.sessionId),
          contains('sess-280'),
        );

        // Confirmed archive DOES evict sess-280 from cached continuations.
        final page1b = await manager.listStoredSessionsPage(key, cwd: '/repo');
        expect(await manager.archiveRemoteSession(key, 'sess-280'), isNull);
        final page2AfterArchive = await manager.listStoredSessionsPage(
          key,
          cwd: '/repo',
          cursor: page1b.nextCursor,
        );
        expect(
          page2AfterArchive.sessions.map((s) => s.sessionId),
          isNot(contains('sess-280')),
        );
        expect(page2AfterArchive.sessions, hasLength(43));

        // Confirmed unarchive-before-resume evicts sess-281 from the bridge's
        // cached continuations too.
        final page1c = await manager.listStoredSessionsPage(key, cwd: '/repo');
        final resumed = await manager.resumeSessionInPlace(
          key,
          acpSessionId: 'sess-281',
          unarchiveFirst: true,
        );
        expect(resumed, isA<AcpSessionLaunchStarted>());
        final resumedKey = (resumed as AcpSessionLaunchStarted).key;
        final page2AfterResume = await manager.listStoredSessionsPage(
          resumedKey,
          cwd: '/repo',
          cursor: page1c.nextCursor,
        );
        expect(
          page2AfterResume.sessions.map((s) => s.sessionId),
          isNot(contains('sess-281')),
        );
      });

      test('retrySetup preserves pending unarchiveFirst after pre-unarchive '
          'failure', () async {
        var failNextUnarchive = true;
        final connector = _connector(
          archive: true,
          onRequest: (transport, id, method, params) {
            if (method == 'session/unarchive' && failNextUnarchive) {
              failNextUnarchive = false;
              transport.replyError(id, -32000, 'Temporary unarchive failure');
              return true;
            }
            return false;
          },
        );
        final manager = build(connector);
        AcpSessionKey? publishedKey;

        final failed = await manager.resumeProviderSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: 'archived-retry',
          cwd: '/repo',
          unarchiveFirst: true,
          onSessionPublished: (key) => publishedKey = key,
        );
        expect(failed, isA<AcpSessionLaunchFailed>());
        expect(publishedKey, isNotNull);
        expect(manager.setupFailure(publishedKey!), isNotNull);

        final retried = await manager.retrySetup(publishedKey!);
        expect(retried, isA<AcpSessionLaunchStarted>());
        final retriedKey = (retried as AcpSessionLaunchStarted).key;
        final methods = connector.transports[retriedKey.bridgeId]!.methods;
        final unarchiveIdx = methods.indexOf('session/unarchive');
        final loadIdx = methods.indexOf('session/load');
        expect(unarchiveIdx, greaterThanOrEqualTo(0));
        expect(loadIdx, greaterThan(unarchiveIdx));
      });

      test(
        'archiveSession handles -32002 cleanly and cleans up local state',
        () async {
          final connector = _connector(
            archive: true,
            onRequest: (transport, id, method, _) {
              if (method != 'session/archive') return false;
              transport.replyError(id, -32002, 'Resource not found');
              return true;
            },
          );
          final manager = build(connector);
          final key = await start(manager);

          await manager.archiveSession(key);
          expect(manager.state.byKeyValue(key.value), isNull);
          expect(await recents.list(), isEmpty);
        },
      );

      test('archiveRemoteSession and unarchiveRemoteSession enforce '
          'capabilities and handle -32002 cleanly', () async {
        final unsupported = build(_connector());
        final uKey = await start(unsupported);
        await expectLater(
          unsupported.archiveSession(uKey),
          throwsA(isA<AcpUnsupportedCapabilityException>()),
        );
        expect(unsupported.state.byKeyValue(uKey.value), isNotNull);
        expect(
          (await unsupported.archiveRemoteSession(uKey, 's2'))?.kind,
          AcpSessionErrorKind.unsupportedCapability,
        );
        expect(
          (await unsupported.unarchiveRemoteSession(uKey, 's2'))?.kind,
          AcpSessionErrorKind.unsupportedCapability,
        );

        final connector = _connector(
          archive: true,
          onRequest: (transport, id, method, params) {
            if ((method == 'session/archive' ||
                    method == 'session/unarchive') &&
                params['sessionId'] == 'missing') {
              transport.replyError(id, -32002, 'Not found');
              return true;
            }
            return false;
          },
        );
        final manager = build(connector);
        final key = await start(manager);

        expect(await manager.archiveRemoteSession(key, 'other-1'), isNull);
        expect(await manager.unarchiveRemoteSession(key, 'other-1'), isNull);
        final missingArchive = await manager.archiveRemoteSession(
          key,
          'missing',
        );
        expect(missingArchive?.kind, AcpSessionErrorKind.protocol);
        final missingUnarchive = await manager.unarchiveRemoteSession(
          key,
          'missing',
        );
        expect(missingUnarchive?.kind, AcpSessionErrorKind.protocol);

        final transport = connector.transports[key.bridgeId]!;
        expect(transport.methods.where((m) => m == 'session/load'), isEmpty);
        expect(transport.methods.where((m) => m == 'session/resume'), isEmpty);
      });

      test('resumeSessionInPlace and resumeProviderSession unarchive before '
          'load when unarchiveFirst is true', () async {
        final connector = _connector(archive: true);
        final manager = build(connector);
        final key = await start(manager);

        final inPlace = await manager.resumeSessionInPlace(
          key,
          acpSessionId: 'archived-in-place',
          unarchiveFirst: true,
        );
        expect(inPlace, isA<AcpSessionLaunchStarted>());
        final inPlaceMethods = connector.transports[key.bridgeId]!.methods;
        final unarchiveIdx = inPlaceMethods.indexOf('session/unarchive');
        final loadIdx = inPlaceMethods.indexOf('session/load');
        expect(unarchiveIdx, greaterThanOrEqualTo(0));
        expect(loadIdx, greaterThan(unarchiveIdx));

        final providerResumed = await manager.resumeProviderSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.claudeAgent,
          acpSessionId: 'archived-provider',
          cwd: '/repo',
          unarchiveFirst: true,
        );
        expect(providerResumed, isA<AcpSessionLaunchStarted>());
        final resumedKey = (providerResumed as AcpSessionLaunchStarted).key;
        final providerMethods =
            connector.transports[resumedKey.bridgeId]!.methods;
        final pUnarchiveIdx = providerMethods.indexOf('session/unarchive');
        final pLoadIdx = providerMethods.indexOf('session/load');
        expect(pUnarchiveIdx, greaterThanOrEqualTo(0));
        expect(pLoadIdx, greaterThan(pUnarchiveIdx));
      });
    });

    group(
      'turn usage, subagent idle usage, and session_info_update.updatedAt',
      () {
        test('records lastTurnUsage on prompt result, childUsages on subagent '
            'idle, and updatedAt on session_info_update', () async {
          final connector = _connector(
            onRequest: (transport, id, method, _) {
              if (method != 'session/prompt') return false;
              transport.reply(id, {
                'stopReason': 'end_turn',
                'usage': {
                  'totalTokens': 300,
                  'inputTokens': 200,
                  'outputTokens': 100,
                  'thoughtTokens': 40,
                },
              });
              return true;
            },
          );
          final manager = build(connector);
          final key = await start(manager);
          final transport = connector.transports[key.bridgeId]!;

          final promptResult = await manager.prompt(key, const [
            AcpTextContent('Hi'),
          ]);
          expect(promptResult.usage?.totalTokens, 300);
          expect(
            manager.state.byKeyValue(key.value)!.lastTurnUsage,
            const AcpTokenUsage(
              totalTokens: 300,
              inputTokens: 200,
              outputTokens: 100,
              thoughtTokens: 40,
            ),
          );

          transport
            ..notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'child-1',
                'title': 'Worker',
                'state': {
                  'state': 'idle',
                  'stopReason': 'end_turn',
                  'usage': {
                    'totalTokens': 90,
                    'inputTokens': 60,
                    'outputTokens': 30,
                  },
                },
              },
            })
            ..notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'child-2',
                'title': 'NoUsage',
                'state': {'state': 'idle', 'stopReason': 'end_turn'},
              },
            })
            ..notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'session_info_update',
                'title': 'Renamed remotely',
                'updatedAt': '2026-11-10T15:45:00.000Z',
              },
            });
          await pumpAcpEventLoop();

          final session = manager.state.byKeyValue(key.value)!;
          expect(
            session.childUsages['child-1'],
            const AcpTokenUsage(
              totalTokens: 90,
              inputTokens: 60,
              outputTokens: 30,
            ),
          );
          expect(session.childUsages.containsKey('child-2'), isFalse);
          expect(session.title, 'Renamed remotely');
          expect(session.sessionUpdatedAt, DateTime.utc(2026, 11, 10, 15, 45));

          // Metadata-only child update preserves childUsages['child-1'],
          // whereas a distinct running -> idle without usage clears it.
          transport.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child-1',
              'title': 'Worker renamed',
            },
          });
          await pumpAcpEventLoop();
          expect(
            manager.state.byKeyValue(key.value)!.childUsages['child-1'],
            isNotNull,
          );

          transport
            ..notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'child-1',
                'state': {'state': 'running'},
              },
            })
            ..notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'subagent_update',
                'sessionId': 'child-1',
                'state': {'state': 'idle', 'stopReason': 'end_turn'},
              },
            });
          await pumpAcpEventLoop();
          expect(
            manager.state
                .byKeyValue(key.value)!
                .childUsages
                .containsKey('child-1'),
            isFalse,
          );

          // Re-populate child-1 usage and verify detach clears childUsages.
          transport.notify('session/update', {
            'sessionId': key.acpSessionId,
            'update': {
              'sessionUpdate': 'subagent_update',
              'sessionId': 'child-1',
              'state': {
                'state': 'idle',
                'usage': {
                  'totalTokens': 30,
                  'inputTokens': 20,
                  'outputTokens': 10,
                },
              },
            },
          });
          await pumpAcpEventLoop();
          expect(
            manager.state.byKeyValue(key.value)!.childUsages['child-1'],
            isNotNull,
          );
          await manager.detachSession(key);
          expect(manager.state.byKeyValue(key.value)!.childUsages, isEmpty);
        });

        test(
          'keeps sessionUpdatedAt separate from lastActivityAt, clamps future '
          'timestamps, ignores replay, and persists explicit null clear',
          () async {
            var now = DateTime.utc(2026, 11, 10, 12);
            final connector = _connector();
            final manager = AcpSessionManager(
              connector: connector,
              recentSessions: recents,
              isProUnlocked: () => true,
              diagnostics: const NoopDiagnosticsLogger(),
              clock: () => now,
            );
            addTearDown(manager.dispose);

            final key = await start(manager);
            final transport = connector.transports[key.bridgeId]!;
            final initialActivity = manager.state
                .byKeyValue(key.value)!
                .lastActivityAt;

            // Future remote timestamp is clamped to local clock.
            transport.notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'session_info_update',
                'updatedAt': '2030-01-01T00:00:00.000Z',
              },
            });
            await pumpAcpEventLoop();
            expect(manager.state.byKeyValue(key.value)!.sessionUpdatedAt, now);

            // Replayed old timestamp does not overwrite sessionUpdatedAt.
            transport.notify('session/update', {
              'sessionId': key.acpSessionId,
              '_meta': {'isReplay': true},
              'update': {
                'sessionUpdate': 'session_info_update',
                'updatedAt': '2025-01-01T00:00:00.000Z',
              },
            });
            await pumpAcpEventLoop();
            expect(manager.state.byKeyValue(key.value)!.sessionUpdatedAt, now);

            // Advance clock; explicit updatedAt: null clears sessionUpdatedAt
            // without bumping lastActivityAt to now and persists to recents.
            now = DateTime.utc(2026, 11, 10, 18);
            transport.notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'session_info_update',
                'updatedAt': null,
              },
            });
            await pumpAcpEventLoop();
            final afterClear = manager.state.byKeyValue(key.value)!;
            expect(afterClear.sessionUpdatedAt, isNull);
            expect(afterClear.lastActivityAt, initialActivity);

            // Wait for debounced recent persistence (500ms).
            await Future<void>.delayed(const Duration(milliseconds: 600));
            final savedRecent = (await recents.list()).single;
            expect(savedRecent.sessionUpdatedAt, isNull);
          },
        );

        test(
          'clears lastTurnUsage on distinct completed turn without usage while '
          'preserving it across repeated v2 idle snapshots',
          () async {
            var promptCount = 0;
            final connector = _connector(
              onRequest: (transport, id, method, _) {
                if (method != 'session/prompt') return false;
                promptCount++;
                if (promptCount == 1) {
                  transport.reply(id, {
                    'stopReason': 'end_turn',
                    'usage': {
                      'totalTokens': 150,
                      'inputTokens': 100,
                      'outputTokens': 50,
                    },
                  });
                } else {
                  transport.reply(id, {'stopReason': 'end_turn'});
                }
                return true;
              },
            );
            final manager = build(connector);
            final key = await start(manager);
            final transport = connector.transports[key.bridgeId]!;

            await manager.prompt(key, const [AcpTextContent('First turn')]);
            expect(
              manager.state.byKeyValue(key.value)!.lastTurnUsage?.totalTokens,
              150,
            );

            // Second v1 turn omits usage -> lastTurnUsage is cleared.
            await manager.prompt(key, const [AcpTextContent('Second turn')]);
            expect(manager.state.byKeyValue(key.value)!.lastTurnUsage, isNull);

            // v2 state_update idle with usage sets lastTurnUsage.
            transport.notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'state_update',
                'state': 'idle',
                'stopReason': 'end_turn',
                'usage': {
                  'totalTokens': 220,
                  'inputTokens': 120,
                  'outputTokens': 100,
                },
              },
            });
            await pumpAcpEventLoop();
            expect(
              manager.state.byKeyValue(key.value)!.lastTurnUsage?.totalTokens,
              220,
            );

            // Repeated idle snapshot (e.g. background terminal exit) omitting
            // usage must PRESERVE lastTurnUsage.
            transport.notify('session/update', {
              'sessionId': key.acpSessionId,
              'update': {
                'sessionUpdate': 'state_update',
                'state': 'idle',
                'background': const <Object?>[],
              },
            });
            await pumpAcpEventLoop();
            expect(
              manager.state.byKeyValue(key.value)!.lastTurnUsage?.totalTokens,
              220,
            );

            // A distinct turn (running -> idle) omitting usage CLEARS it.
            transport
              ..notify('session/update', {
                'sessionId': key.acpSessionId,
                'update': {'sessionUpdate': 'state_update', 'state': 'running'},
              })
              ..notify('session/update', {
                'sessionId': key.acpSessionId,
                'update': {
                  'sessionUpdate': 'state_update',
                  'state': 'idle',
                  'stopReason': 'end_turn',
                },
              });
            await pumpAcpEventLoop();
            expect(manager.state.byKeyValue(key.value)!.lastTurnUsage, isNull);
          },
        );
      },
    );
  });
}
