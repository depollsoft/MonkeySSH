// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_model_provider_override.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_model_provider_store.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';

import '../../helpers/acp_test_fakes.dart';

const _agentId = AcpBuiltinProviderIds.copilotCli;

/// A scripted agent: what it advertises and how it answers `auth/*` and
/// `providers/*`.
class _Agent {
  _Agent({
    this.authStatus = true,
    this.providers = true,
    this.logout = false,
    this.quota,
  });

  final bool authStatus;
  final bool providers;
  final bool logout;
  void Function(String method)? beforeReply;

  Map<String, Object?> status = {
    'state': 'authenticated',
    'accounts': [
      {
        'label': 'Claude Max',
        'email': 'dev@example.com',
        'organization': 'Example Inc.',
        'active': true,
      },
    ],
  };

  /// Answer to `quota/status`, which is only advertised when set at first.
  /// Without one later, the agent answers with an error.
  Map<String, Object?>? quota;

  /// Sent as an update right before each answer to `quota/status`.
  Map<String, Object?>? quotaUpdate;

  /// Collects the ids of `quota/status` requests instead of answering them.
  List<Object?>? heldQuotaRequests;

  /// When set, `session/prompt` fails with this error.
  Map<String, Object?>? promptError;

  /// Sent right after the `auth/status` answer, in the same read.
  Map<String, Object?>? updateAfterStatus;

  /// When set, `auth/status` triggers this async callback after replying.
  void Function(FakeAcpTransport transport)? onAuthStatusReply;

  /// When true, `session/new` rejects with `-32000` (authentication required).
  bool failSessionNewWithAuthRequired = false;

  /// When true, `session/prompt` rejects with `-32000` (authentication required).
  bool failPromptWithAuthRequired = false;

  /// `providers/set` answers this error code when set.
  int? setErrorCode;

  Map<String, Object?> get capabilities => <String, Object?>{
    'loadSession': true,
    'sessionCapabilities': <String, Object?>{'resume': <String, Object?>{}},
    'auth': <String, Object?>{
      if (authStatus) 'status': <String, Object?>{},
      if (logout) 'logout': <String, Object?>{},
    },
    if (providers) 'providers': <String, Object?>{},
    if (quota != null) 'quota': <String, Object?>{},
  };

  FakeAcpBridgeConnector connector({
    MonkeyMuxAcpBridgeMetadata Function(String)? metadataBuilder,
  }) => FakeAcpBridgeConnector(
    metadataBuilder: metadataBuilder,
    transportFactory: (_, _, _, {required takeOver}) => FakeAcpTransport(
      agentCapabilities: capabilities,
      autoReplyPrompt: true,
      onRequest: (transport, id, method, params) {
        beforeReply?.call(method);
        switch (method) {
          case 'initialize':
            transport.reply(id, <String, Object?>{
              'protocolVersion': 1,
              'agentCapabilities': capabilities,
              'authMethods': [
                {'id': 'login', 'name': 'Login'},
              ],
            });
            return true;
          case 'auth/status':
            transport.reply(id, status);
            final update = updateAfterStatus;
            if (update != null) transport.notify('auth/status_update', update);
            onAuthStatusReply?.call(transport);
            return true;
          case 'session/new':
            if (!failSessionNewWithAuthRequired) return false;
            transport.replyError(id, -32000, 'Authentication required');
            return true;
          case 'quota/status' when heldQuotaRequests != null:
            heldQuotaRequests!.add(id);
            return true;
          case 'quota/status':
            if (quotaUpdate case final update?) {
              transport.notify('quota/status_update', update);
            }
            final snapshot = quota;
            if (snapshot == null) {
              transport.replyError(id, -32603, 'No quota');
            } else {
              transport.reply(id, snapshot);
            }
            return true;
          case 'session/prompt' when promptError != null:
            transport.push({'jsonrpc': '2.0', 'id': id, 'error': promptError});
            return true;
          case 'session/prompt':
            if (!failPromptWithAuthRequired) return false;
            transport.replyError(id, -32000, 'Authentication required');
            return true;
          case 'providers/list':
            transport.reply(id, <String, Object?>{
              'providers': [
                {
                  'providerId': 'main',
                  'supported': ['anthropic', 'bedrock'],
                  'required': false,
                  'current': {
                    'apiType': 'anthropic',
                    'baseUrl': 'https://api.anthropic.com',
                  },
                },
              ],
            });
            return true;
          case 'providers/set':
            final code = setErrorCode;
            if (code == null) return false;
            transport.replyError(id, code, 'Unsupported apiType');
            return true;
        }
        return false;
      },
    ),
  );
}

/// Delivers frames the way a MonkeyMux bridge does, with replay marked.
final class _DecodedTransport implements AcpDecodedTransport {
  final frames = StreamController<AcpDecodedFrame>();
  final written = <Map<String, Object?>>[];

  @override
  Stream<List<int>> get incoming => throw StateError('decoded only');

  @override
  Stream<AcpDecodedFrame> get incomingFrames => frames.stream;

  @override
  Future<void> write(List<int> bytes) async {
    written.add(
      (jsonDecode(utf8.decode(bytes).trim()) as Map).cast<String, Object?>(),
    );
  }

  void send(Map<String, Object?> message, {bool isReplay = false}) =>
      frames.add(
        AcpDecodedFrame(message: message, byteLength: 64, isReplay: isReplay),
      );

  @override
  Future<void> close() => frames.close();
}

const _gateway = AcpModelProviderOverride.route(
  providerId: 'main',
  apiType: 'anthropic',
  baseUrl: 'https://gateway.example.com/v1',
  headers: [AcpMcpNameValue(name: 'Authorization', value: 'Bearer s3cret')],
);

/// Registers tests for sign-in state and model provider settings.
void registerDomainServicesAcpAuthProvidersManagerTests() {
  group('acp auth status and model providers', () {
    late AppDatabase database;
    late SettingsService settings;
    late AcpModelProviderStore store;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      settings = SettingsService(database);
      store = AcpModelProviderStore(
        settings,
        SecretEncryptionService.forTesting(),
      );
    });

    tearDown(() => database.close());

    AcpSessionManager build(
      FakeAcpBridgeConnector connector, {
      Duration authStatusRefreshWait = const Duration(milliseconds: 50),
    }) {
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: AcpRecentSessionsService(settings),
        modelProviders: store,
        isProUnlocked: () => true,
        diagnostics: const NoopDiagnosticsLogger(),
        authStatusRefreshWait: authStatusRefreshWait,
      );
      addTearDown(manager.dispose);
      return manager;
    }

    Future<AcpSessionKey> start(AcpSessionManager manager) async {
      final result = await manager.startNewSession(
        hostId: 1,
        providerId: _agentId,
        cwd: '/repo',
      );
      expect(result, isA<AcpSessionLaunchStarted>());
      return (result as AcpSessionLaunchStarted).key;
    }

    AcpAuthStatus? authOf(AcpSessionManager manager, AcpSessionKey key) =>
        manager.state.byKeyValue(key.value)?.authStatus;

    group('usage limits', () {
      Map<String, Object?> plan(num used) => {
        'pools': [
          {
            'poolId': 'plan',
            'label': 'Plan usage',
            'meters': [
              {
                'meterId': 'five_hour',
                'label': '5-hour limit',
                'usedPercent': used,
                'window': 'PT5H',
                'resetsAt': '2026-12-22T18:00:00Z',
              },
            ],
          },
        ],
      };
      num? usedOf(AcpSessionManager manager, AcpSessionKey key) => manager.state
          .byKeyValue(key.value)!
          .quota
          ?.pools
          .single
          .meters
          .single
          .usedPercent;

      test('are read once the session is ready, then follow pushes', () async {
        final agent = _Agent(quota: plan(10));
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();
        final wire = connector.transports[key.bridgeId]!;
        expect(usedOf(manager, key), 10);
        expect(
          wire.methods.skipWhile((method) => method != 'session/new'),
          contains('quota/status'),
        );

        var changes = 0;
        final sub = manager.states.listen((_) => changes++);
        addTearDown(sub.cancel);
        wire.notify('quota/status_update', plan(42));
        await pumpAcpEventLoop();
        expect(usedOf(manager, key), 42);
        expect(changes, 1);

        // The same figures again rebuild nothing.
        wire
          ..notify('quota/status_update', plan(42))
          ..notify('quota/status_update', {'pools': 'junk'});
        await pumpAcpEventLoop();
        expect(changes, 1);
        expect(usedOf(manager, key), 42);
      });

      test('are never asked for without the capability', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await manager.refreshQuota(key);
        final wire = connector.transports[key.bridgeId]!
          ..notify('quota/status_update', plan(42));
        await pumpAcpEventLoop();
        expect(wire.methods, isNot(contains('quota/status')));
        expect(usedOf(manager, key), isNull);
      });

      test('are unknown once the agent answers with an error', () async {
        final agent = _Agent(quota: plan(10));
        final manager = build(agent.connector());
        final key = await start(manager);
        await pumpAcpEventLoop();
        agent.quota = null;
        await manager.refreshQuota(key);
        expect(usedOf(manager, key), isNull);
        final state = manager.state.byKeyValue(key.value)!;
        expect(state.status, AcpConnectionStatus.ready);
        expect(state.error, isNull);
      });

      test('follow an update that came during a read', () async {
        final agent = _Agent(quota: plan(10));
        final manager = build(agent.connector());
        final key = await start(manager);
        await pumpAcpEventLoop();
        // The agent never answers with older figures than its last update.
        agent
          ..quotaUpdate = plan(20)
          ..quota = plan(21);
        await manager.refreshQuota(key);
        expect(usedOf(manager, key), 21);
        // An error does not take back what it just reported.
        agent
          ..quotaUpdate = plan(30)
          ..quota = null;
        await manager.refreshQuota(key);
        expect(usedOf(manager, key), 30);
      });

      test('are read again after sign-out and once the transport '
          'recovers', () async {
        final agent = _Agent(quota: plan(10), logout: true);
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();
        agent.quota = plan(20);
        expect(await manager.logout(key), isNull);
        await pumpAcpEventLoop();
        expect(usedOf(manager, key), 20);

        agent.quota = plan(30);
        MonkeyMuxAcpTransportState transport(
          MonkeyMuxAcpTransportStatus status,
        ) => MonkeyMuxAcpTransportState(
          status: status,
          bridgeId: key.bridgeId,
          lastDeliveredSequence: 0,
        );
        connector.stateControllers.last
          ..add(transport(MonkeyMuxAcpTransportStatus.reconnecting))
          ..add(transport(MonkeyMuxAcpTransportStatus.connected));
        await pumpAcpEventLoop();
        expect(usedOf(manager, key), 30);
      });

      test('are read again when the transport went down during a '
          'read', () async {
        final agent = _Agent(quota: plan(10));
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();
        final held = agent.heldQuotaRequests = [];
        final reading = manager.refreshQuota(key);
        await pumpAcpEventLoop();
        for (final status in [
          MonkeyMuxAcpTransportStatus.reconnecting,
          MonkeyMuxAcpTransportStatus.connected,
        ]) {
          connector.stateControllers.last.add(
            MonkeyMuxAcpTransportState(
              status: status,
              bridgeId: key.bridgeId,
              lastDeliveredSequence: 0,
            ),
          );
        }
        await pumpAcpEventLoop();
        expect(held, hasLength(1));

        // The bridge replays the answer. An update after it was dropped.
        agent
          ..heldQuotaRequests = null
          ..quota = plan(30);
        connector.transports[key.bridgeId]!.reply(held.single, plan(20));
        await reading;
        await pumpAcpEventLoop();
        expect(usedOf(manager, key), 30);
      });

      test('drop updates a bridge replays', () async {
        final transport = _DecodedTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        addTearDown(client.close);
        final received = <Map<String, Object?>>[];
        client.quotaStatusUpdates.listen(received.add);
        Map<String, Object?> update(num used) => {
          'jsonrpc': '2.0',
          'method': 'quota/status_update',
          'params': plan(used),
        };
        transport
          ..send(update(1), isReplay: true)
          ..send(update(2));
        await pumpAcpEventLoop();
        expect(received, [plan(2)]);
      });

      test('name the limit that stopped a prompt', () async {
        final agent = _Agent(quota: plan(100))
          ..promptError = {
            'code': -32003,
            'message': 'Quota exceeded',
            'data': {'poolId': 'plan', 'meterId': 'five_hour'},
          };
        final manager = build(agent.connector());
        final key = await start(manager);
        await pumpAcpEventLoop();
        await expectLater(
          manager.prompt(key, const [AcpTextContent('Hi')]),
          throwsA(anything),
        );
        await pumpAcpEventLoop();
        final error = manager.state.byKeyValue(key.value)!.error!;
        expect(error.message, '5-hour limit reached.');
        expect(error.limit!.resetsAt, DateTime.utc(2026, 12, 22, 18));
        expect(error.kind, AcpSessionErrorKind.protocol);

        agent.promptError = {
          'code': -32003,
          'message': 'You have used all of your plan.',
        };
        await expectLater(
          manager.prompt(key, const [AcpTextContent('Hi')]),
          throwsA(anything),
        );
        await pumpAcpEventLoop();
        final second = manager.state.byKeyValue(key.value)!.error!;
        expect(second.message, 'You have used all of your plan.');
        expect(second.limit!.label, isNull);
      });
    });

    group('sign-in state', () {
      test('is read after initialize when the agent advertises it', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();

        final status = authOf(manager, key)!;
        expect(status.state, AcpAuthState.authenticated);
        expect(status.accounts.single.email, 'dev@example.com');
        expect(status.accounts.single.organization, 'Example Inc.');
        expect(status.accounts.single.active, isTrue);
        expect(connector.transports[key.bridgeId]!.methods, [
          'initialize',
          'auth/status',
          'session/new',
        ]);
      });

      test('is never asked for without the capability', () async {
        final agent = _Agent(authStatus: false);
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();

        expect(authOf(manager, key), isNull);
        expect(
          connector.transports[key.bridgeId]!.methods,
          isNot(contains('auth/status')),
        );
      });

      test('follows auth/status_update pushes', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();

        connector.transports[key.bridgeId]!.notify('auth/status_update', {
          'state': 'unauthenticated',
        });
        await pumpAcpEventLoop();
        expect(authOf(manager, key)!.state, AcpAuthState.unauthenticated);
        expect(authOf(manager, key)!.accounts, isEmpty);

        connector.transports[key.bridgeId]!.notify('auth/status_update', {
          'state': 'authenticated',
          'accounts': [
            {'label': 'Custom model gateway', 'active': true},
          ],
        });
        await pumpAcpEventLoop();
        expect(
          authOf(manager, key)!.accounts.single.label,
          'Custom model gateway',
        );
      });

      test('an update in the same read as the answer wins', () async {
        final agent = _Agent()
          ..updateAfterStatus = {'state': 'unauthenticated'};
        final manager = build(agent.connector());
        final key = await start(manager);
        await pumpAcpEventLoop();

        expect(authOf(manager, key)!.state, AcpAuthState.unauthenticated);
      });

      test('is read again after sign-in and sign-out', () async {
        final agent = _Agent(logout: true)
          ..status = {'state': 'unauthenticated'};
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();
        final wire = connector.transports[key.bridgeId]!;
        expect(authOf(manager, key)!.state, AcpAuthState.unauthenticated);

        agent.status = {
          'state': 'authenticated',
          'accounts': [
            {'label': 'ChatGPT Plus', 'name': 'Dev'},
          ],
        };
        final login = manager.state.byKeyValue(key.value)!.authMethods.single;
        expect(await manager.authenticateSession(key, login), isNull);
        await pumpAcpEventLoop();
        expect(authOf(manager, key)!.accounts.single.name, 'Dev');

        agent.status = {'state': 'unauthenticated'};
        expect(await manager.logout(key), isNull);
        await pumpAcpEventLoop();
        expect(authOf(manager, key)!.state, AcpAuthState.unauthenticated);
        expect(
          wire.methods.where((method) => method == 'auth/status'),
          hasLength(3),
        );
      });

      test('is read again once the transport recovers', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await pumpAcpEventLoop();
        final wire = connector.transports[key.bridgeId]!;

        agent.status = {'state': 'unauthenticated'};
        MonkeyMuxAcpTransportState transport(
          MonkeyMuxAcpTransportStatus status,
        ) => MonkeyMuxAcpTransportState(
          status: status,
          bridgeId: key.bridgeId,
          lastDeliveredSequence: 0,
        );
        connector.stateControllers.last
          ..add(transport(MonkeyMuxAcpTransportStatus.reconnecting))
          ..add(transport(MonkeyMuxAcpTransportStatus.connected));
        await pumpAcpEventLoop();

        expect(
          wire.methods.where((method) => method == 'auth/status'),
          hasLength(2),
        );
        expect(authOf(manager, key)!.state, AcpAuthState.unauthenticated);
      });

      test('refreshAuthStatus waits for async auth/status_update and clears authenticationRequired', () async {
        final agent = _Agent()
          ..status = {'state': 'unauthenticated'}
          ..failPromptWithAuthRequired = true;
        final connector = agent.connector();
        final manager = build(
          connector,
          authStatusRefreshWait: const Duration(milliseconds: 250),
        );
        final key = await start(manager);
        await pumpAcpEventLoop();

        await expectLater(
          manager.prompt(key, const [AcpTextContent('hello')]),
          throwsA(isA<AcpRemoteException>()),
        );
        await pumpAcpEventLoop();
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );

        // Simulate claude-agent-acp answering from cache while probing
        // `claude auth status --json` asynchronously and pushing the update.
        agent.onAuthStatusReply = (transport) {
          Timer(const Duration(milliseconds: 10), () {
            transport.notify('auth/status_update', {
              'state': 'authenticated',
              'accounts': [
                {
                  'label': 'Claude Max',
                  'email': 'dev@example.com',
                  'active': true,
                },
              ],
            });
          });
        };

        final refreshed = await manager.refreshAuthStatus(key);
        expect(refreshed?.state, AcpAuthState.authenticated);
        final updated = manager.state.byKeyValue(key.value)!;
        expect(updated.status, AcpConnectionStatus.ready);
        expect(updated.pendingAuthentication, isFalse);
        expect(updated.error, isNull);
        expect(updated.authStatus?.accounts.single.email, 'dev@example.com');
      });

      test('unchanged cached authenticated auth/status preserves newer auth failure and holds queued prompts', () async {
        final agent = _Agent()..failPromptWithAuthRequired = true;
        final connector = agent.connector();
        final manager = build(
          connector,
          authStatusRefreshWait: const Duration(milliseconds: 250),
        );
        final key = await start(manager);
        await pumpAcpEventLoop();

        // Tracker starts with cached `authenticated` from initial auth/status.
        expect(authOf(manager, key)!.state, AcpAuthState.authenticated);

        // Prompt fails with authenticationRequired while a follow-up prompt is
        // queued behind it.
        final firstPrompt = manager.prompt(key, const [
          AcpTextContent('first'),
        ]);
        final queuedPrompt = manager.prompt(key, const [
          AcpTextContent('queued'),
        ]);
        await expectLater(firstPrompt, throwsA(isA<AcpRemoteException>()));
        await pumpAcpEventLoop();

        final wire = connector.transports[key.bridgeId]!;
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );
        expect(
          wire.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );

        // Simulate claude-agent-acp replying from stale cache (`authenticated`)
        // while an async probe discovers the account is signed out.
        final probeReady = Completer<void>();
        agent.onAuthStatusReply = (transport) {
          unawaited(
            probeReady.future.then((_) {
              transport.notify('auth/status_update', {
                'state': 'unauthenticated',
              });
            }),
          );
        };

        final refreshFuture = manager.refreshAuthStatus(key);
        await pumpAcpEventLoop();

        // The immediate cached `authenticated` reply must NOT clear the newer
        // auth failure or drain the queued prompt.
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );
        expect(
          wire.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );

        // Once the async probe reports `unauthenticated`, refresh finishes with
        // unauthenticated and still preserves the auth-required state.
        probeReady.complete();
        final firstRefresh = await refreshFuture;
        expect(firstRefresh?.state, AcpAuthState.unauthenticated);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );
        expect(
          wire.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );

        // After the user signs in, an actual transition (`unauthenticated` ->
        // `authenticated`) clears the failure and drains the queued prompt.
        agent
          ..failPromptWithAuthRequired = false
          ..status = {'state': 'unauthenticated'}
          ..onAuthStatusReply = (transport) {
            Timer(const Duration(milliseconds: 10), () {
              transport.notify('auth/status_update', {
                'state': 'authenticated',
                'accounts': [
                  {'label': 'Claude Max', 'active': true},
                ],
              });
            });
          };

        final recovered = await manager.refreshAuthStatus(key);
        expect(recovered?.state, AcpAuthState.authenticated);
        await expectLater(queuedPrompt, completes);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        expect(
          wire.methods.where((method) => method == 'session/prompt'),
          hasLength(2),
        );

        // If a later prompt fails while authStatus is still `authenticated`
        // and an async probe pushes a fresh `auth/status_update(authenticated)`
        // after the user re-authenticates out-of-band, that fresh push clears
        // the failure too.
        agent.failPromptWithAuthRequired = true;
        final secondFailedPrompt = manager.prompt(key, const [
          AcpTextContent('third'),
        ]);
        await expectLater(
          secondFailedPrompt,
          throwsA(isA<AcpRemoteException>()),
        );
        await pumpAcpEventLoop();
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );

        agent
          ..failPromptWithAuthRequired = false
          ..status = {'state': 'authenticated'}
          ..onAuthStatusReply = (transport) {
            Timer(const Duration(milliseconds: 10), () {
              transport.notify('auth/status_update', {
                'state': 'authenticated',
              });
            });
          };
        final pushedRecovery = await manager.refreshAuthStatus(key);
        expect(pushedRecovery?.state, AcpAuthState.authenticated);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
      });

      test('launch auth chooser refresh stays open while unauthenticated and retries once signed in', () async {
        final agent = _Agent()
          ..status = {'state': 'unauthenticated'}
          ..failSessionNewWithAuthRequired = true;
        final connector = agent.connector();
        final manager = build(connector);

        AcpSessionError? firstRefreshError;
        AcpSessionError? secondRefreshError;
        final launched = await manager.startNewSession(
          hostId: 1,
          providerId: _agentId,
          cwd: '/repo',
          chooseAuthentication: (request) async {
            expect(request.refreshAuthentication, isNotNull);
            firstRefreshError = await request.refreshAuthentication!();

            // User finishes out-of-band auth; next probe pushes authenticated.
            agent
              ..failSessionNewWithAuthRequired = false
              ..onAuthStatusReply = (transport) {
                Timer(const Duration(milliseconds: 10), () {
                  transport.notify('auth/status_update', {
                    'state': 'authenticated',
                    'accounts': [
                      {'label': 'Claude Max', 'active': true},
                    ],
                  });
                });
              };
            secondRefreshError = await request.refreshAuthentication!();
            return const AcpAuthenticationCompleted();
          },
        );

        expect(
          firstRefreshError?.kind,
          AcpSessionErrorKind.authenticationRequired,
        );
        expect(secondRefreshError, isNull);
        expect(launched, isA<AcpSessionLaunchStarted>());
      });

      test('restartAfterSignIn with requireRestart blocks shared bridges and preserves auth failure', () async {
        final agent = _Agent(authStatus: false)
          ..failPromptWithAuthRequired = true;
        final transport = FakeAcpTransport(
          agentCapabilities: {
            ...agent.capabilities,
            'sessionCapabilities': {
              'resume': <String, Object?>{},
              'fork': <String, Object?>{},
            },
          },
          autoReplyPrompt: true,
          onRequest: (t, id, method, _) {
            if (method == 'session/prompt' &&
                agent.failPromptWithAuthRequired) {
              t.replyError(id, -32000, 'Authentication required');
              return true;
            }
            return false;
          },
        );
        final connector = FakeAcpBridgeConnector(
          transportFactory: (_, _, _, {required takeOver}) => transport,
        );
        final manager = build(connector);
        final key = await start(manager);
        final forked = await manager.forkSession(key);
        expect(forked, isA<AcpSessionLaunchStarted>());
        final siblingKey = (forked as AcpSessionLaunchStarted).key;
        expect(siblingKey.bridgeId, key.bridgeId);

        final firstPrompt = manager.prompt(key, const [
          AcpTextContent('first'),
        ]);
        final queuedPrompt = manager.prompt(key, const [
          AcpTextContent('queued'),
        ]);
        await expectLater(firstPrompt, throwsA(isA<AcpRemoteException>()));
        await pumpAcpEventLoop();

        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );
        expect(
          transport.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );

        // Refresh must not clear auth-required or drain queued prompts when
        // restarting is blocked by a sibling session on the same bridge.
        final blocked = await manager.restartAfterSignIn(
          key,
          requireRestart: true,
        );
        expect(blocked, isA<AcpSessionLaunchBlocked>());
        expect(
          (blocked as AcpSessionLaunchBlocked).decision.blockingSessionKeys,
          [siblingKey.value],
        );
        expect(connector.stoppedBridges, isEmpty);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.authenticationRequired,
        );
        expect(
          transport.methods.where((method) => method == 'session/prompt'),
          hasLength(1),
        );

        // A completed sign-in (`requireRestart: false`) keeps the shortcut.
        agent.failPromptWithAuthRequired = false;
        final markedSignedIn = await manager.restartAfterSignIn(key);
        expect(markedSignedIn, isA<AcpSessionLaunchStarted>());
        await expectLater(queuedPrompt, completes);
        expect(
          manager.state.byKeyValue(key.value)!.status,
          AcpConnectionStatus.ready,
        );
        expect(
          transport.methods.where((method) => method == 'session/prompt'),
          hasLength(2),
        );
      });

      test('a fork starts from what the connection already knows', () async {
        final agent = _Agent();
        final transport = FakeAcpTransport(
          agentCapabilities: {
            ...agent.capabilities,
            'sessionCapabilities': {
              'resume': <String, Object?>{},
              'fork': <String, Object?>{},
            },
          },
          onRequest: (transport, id, method, params) {
            if (method != 'auth/status') return false;
            transport.reply(id, agent.status);
            return true;
          },
        );
        final manager = build(
          FakeAcpBridgeConnector(
            transportFactory: (_, _, _, {required takeOver}) => transport,
          ),
        );
        final key = await start(manager);
        await pumpAcpEventLoop();

        final fork = await manager.forkSession(key);
        final forkKey = (fork as AcpSessionLaunchStarted).key;
        expect(authOf(manager, forkKey)!.state, AcpAuthState.authenticated);
        expect(
          transport.methods.where((method) => method == 'auth/status'),
          hasLength(1),
        );
      });

      test('the client drops replayed updates and keeps live ones', () async {
        final transport = _DecodedTransport();
        final client = AcpClient(AcpJsonRpcConnection(transport: transport));
        addTearDown(client.close);
        final received = <AcpAuthStatus>[];
        client.authStatusUpdates.listen(received.add);

        Map<String, Object?> update(String state) => {
          'jsonrpc': '2.0',
          'method': 'auth/status_update',
          'params': {'state': state},
        };
        transport
          ..send(update('authenticated'), isReplay: true)
          ..send(update('unauthenticated'));
        await pumpAcpEventLoop();

        expect(received.map((status) => status.state), [
          AcpAuthState.unauthenticated,
        ]);
      });

      test('parses an account description', () {
        final status = AcpAuthStatus.fromJson({
          'state': 'authenticated',
          'accounts': [
            {'label': 'Anthropic API key', 'description': 'API key helper'},
          ],
        });
        expect(status.accounts.single.description, 'API key helper');
      });
    });

    group('model providers', () {
      test('saving sends providers/set and stores it encrypted', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);

        expect(await manager.listModelProviders(key), hasLength(1));
        await manager.saveModelProvider(key, _gateway);

        final set = connector.transports[key.bridgeId]!
            .paramsFor('providers/set')
            .single;
        expect(set, {
          'providerId': 'main',
          'apiType': 'anthropic',
          'baseUrl': 'https://gateway.example.com/v1',
          'headers': {'Authorization': 'Bearer s3cret'},
        });
        final raw = await settings.getString(
          '${SettingKeys.acpModelProvidersPrefix}[1,"$_agentId"]',
        );
        expect(raw, isNot(contains('s3cret')));
        expect(await manager.savedModelProviders(key), [_gateway]);
      });

      test('turning a provider off sends providers/disable', () async {
        final agent = _Agent();
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);

        await manager.saveModelProvider(
          key,
          const AcpModelProviderOverride.disabled('main'),
        );
        expect(
          connector.transports[key.bridgeId]!.paramsFor('providers/disable'),
          [
            {'providerId': 'main'},
          ],
        );
        expect(await manager.savedModelProviders(key), [
          const AcpModelProviderOverride.disabled('main'),
        ]);
      });

      test('a refused setting is not saved', () async {
        final agent = _Agent()..setErrorCode = -32602;
        final manager = build(agent.connector());
        final key = await start(manager);

        await expectLater(
          manager.saveModelProvider(key, _gateway),
          throwsA(
            isA<AcpModelProviderException>().having(
              (error) => error.message,
              'message',
              contains('Unsupported apiType'),
            ),
          ),
        );
        expect(await manager.savedModelProviders(key), isEmpty);
      });

      test('saved settings reach a new agent before session/new', () async {
        await store.save(1, _agentId, _gateway);
        await store.save(
          1,
          _agentId,
          const AcpModelProviderOverride.disabled('openai'),
        );
        final agent = _Agent(authStatus: false);
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);

        final wire = connector.transports[key.bridgeId]!;
        expect(wire.methods, [
          'initialize',
          'providers/set',
          'providers/disable',
          'session/new',
        ]);
        expect(wire.paramsFor('providers/set').single['headers'], {
          'Authorization': 'Bearer s3cret',
        });
        expect(manager.state.byKeyValue(key.value)!.warning, isNull);
      });

      for (final lockAt in [
        null,
        'initialize',
        'providers/set',
        'already loaded',
        'peer load failed',
        'peer load finished',
      ]) {
        test(
          'a restored adapter checks provider settings and peer load ($lockAt)',
          () async {
            await store.save(1, _agentId, _gateway);
            await store.save(
              1,
              _agentId,
              const AcpModelProviderOverride.disabled('second'),
            );
            final agent = _Agent(authStatus: false);
            final joining = lockAt?.startsWith('peer load') ?? false;
            var checks = 0;
            final connector = agent.connector(
              metadataBuilder: (id) {
                final busy = joining && ++checks <= 2;
                final loaded =
                    lockAt == 'already loaded' ||
                    (lockAt == 'peer load finished' && !busy);
                return MonkeyMuxAcpBridgeMetadata(
                  id: id,
                  provider: 'Copilot CLI',
                  providerId: _agentId,
                  commandHash: 'hash',
                  state: MonkeyMuxAcpProviderState.running,
                  openSessionIds: const {'existing'},
                  recoveryPending: !loaded,
                  sessionId: loaded ? 'existing' : null,
                  clientCount: 1,
                  pendingRequestCount: 0,
                  inFlightTurnCount: busy ? 1 : 0,
                  lastActivity: DateTime(2026),
                  startedAt: DateTime(2026),
                  nextSequence: 4,
                );
              },
            );
            final manager = build(connector);
            agent.beforeReply = (method) {
              if (method == lockAt) manager.setAppLocked(locked: true);
            };
            final key = AcpSessionKey.of(
              hostId: 1,
              providerId: _agentId,
              bridgeId: 'new',
              acpSessionId: 'existing',
            );
            final result = await manager.reconnectSession(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: key.bridgeId,
              acpSessionId: key.acpSessionId,
              cwd: '/repo',
              knownRemoteBridge: MonkeyMuxAcpBridgeMetadata(
                id: key.bridgeId,
                provider: 'Copilot CLI',
                providerId: _agentId,
                commandHash: 'hash',
                state: MonkeyMuxAcpProviderState.running,
                openSessionIds: {key.acpSessionId},
                recoveryPending: true,
                clientCount: 1,
                writer: MonkeyMuxAcpLeaseHolder(
                  label: 'old',
                  lastActiveAt: DateTime(2026),
                  stale: true,
                ),
                pendingRequestCount: 0,
                // The old writer may have disconnected, or begun loading
                // while this client waited for admission.
                inFlightTurnCount: lockAt == null ? 1 : 0,
                lastActivity: DateTime(2026),
                startedAt: DateTime(2026),
                nextSequence: 2,
              ),
            );
            final methods = connector.transports[key.bridgeId]!.methods;
            if (joining) expect(checks, greaterThanOrEqualTo(3));
            if (lockAt == 'peer load failed') {
              expect(methods, isNot(contains('session/load')));
              expect(methods, isNot(contains('session/resume')));
              expect(
                (result as AcpSessionLaunchFailed).error.retryable,
                isTrue,
              );
              expect(manager.liveSessionKeyValues, isEmpty);
              return;
            }
            if (lockAt == 'already loaded' || lockAt == 'peer load finished') {
              expect(result, isA<AcpSessionLaunchStarted>());
              expect(methods, isNot(contains('providers/set')));
            } else if (lockAt == null) {
              expect(result, isA<AcpSessionLaunchStarted>());
              expect(
                methods,
                containsAllInOrder([
                  'initialize',
                  'providers/set',
                  'providers/disable',
                  'session/load',
                ]),
              );
            } else {
              expect(result, isA<AcpSessionLaunchFailed>());
              expect(methods, [
                'initialize',
                if (lockAt == 'providers/set') 'providers/set',
              ]);
            }
          },
        );
      }

      test('saved settings are not sent without the capability', () async {
        await store.save(1, _agentId, _gateway);
        final agent = _Agent(providers: false);
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);

        final wire = connector.transports[key.bridgeId]!;
        expect(wire.methods, isNot(contains('providers/set')));
        await expectLater(
          manager.listModelProviders(key),
          throwsA(isA<AcpModelProviderException>()),
        );
        await expectLater(
          manager.saveModelProvider(
            key,
            const AcpModelProviderOverride.disabled('main'),
          ),
          throwsA(isA<AcpModelProviderException>()),
        );
        expect(wire.methods, isNot(contains('providers/disable')));
        expect(await manager.savedModelProviders(key), [_gateway]);
      });

      test('reattaching to a running agent does not send them again', () async {
        final agent = _Agent(authStatus: false);
        final connector = agent.connector();
        final first = build(connector);
        final key = await start(first);
        await first.saveModelProvider(key, _gateway);
        await first.detachSession(key);

        // Same app run: the initialization is restored.
        expect(
          await first.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          ),
          isA<AcpSessionLaunchStarted>(),
        );
        expect(
          connector.transports[key.bridgeId]!.methods,
          isNot(contains('providers/set')),
        );
        await first.detachSession(key);

        // After an app restart the live process already holds it.
        final second = build(connector);
        expect(
          await second.reconnectSession(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: key.acpSessionId,
            cwd: '/repo',
          ),
          isA<AcpSessionLaunchStarted>(),
        );
        expect(connector.transports[key.bridgeId]!.methods, [
          'initialize',
          'session/load',
        ]);
      });

      test('a refused or unreadable saved setting warns the chat', () async {
        await store.save(1, _agentId, _gateway);
        final agent = _Agent(authStatus: false)..setErrorCode = -32603;
        final manager = build(agent.connector());
        final key = await start(manager);

        final warning = manager.state.byKeyValue(key.value)!.warning;
        expect(warning?.message, contains('saved model provider'));
        expect(warning?.message, isNot(contains('gateway.example.com')));
      });

      test('an unreadable saved setting is skipped', () async {
        await store.save(1, _agentId, _gateway);
        final otherDevice = AcpModelProviderStore(
          settings,
          SecretEncryptionService.forTesting(),
        );
        final agent = _Agent(authStatus: false);
        final connector = agent.connector();
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: AcpRecentSessionsService(settings),
          modelProviders: otherDevice,
          isProUnlocked: () => true,
          diagnostics: const NoopDiagnosticsLogger(),
        );
        addTearDown(manager.dispose);
        final key = await start(manager);

        expect(
          connector.transports[key.bridgeId]!.methods,
          isNot(contains('providers/set')),
        );
        expect(
          manager.state.byKeyValue(key.value)!.warning?.kind,
          AcpSessionErrorKind.unknown,
        );
      });

      test('forgetting stops sending it to new agents', () async {
        final agent = _Agent(authStatus: false);
        final connector = agent.connector();
        final manager = build(connector);
        final key = await start(manager);
        await manager.saveModelProvider(key, _gateway);
        await manager.forgetModelProvider(key, 'main');
        expect(await manager.savedModelProviders(key), isEmpty);

        final next = await start(manager);
        expect(
          connector.transports[next.bridgeId]!.methods,
          isNot(contains('providers/set')),
        );
      });
    });
  });
}
