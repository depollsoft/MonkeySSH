// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/connection_attention.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/models/acp_request_focus.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';

import '../../support/fake_acp_session_manager.dart';

class _MockSshClient extends Mock implements SSHClient {}

class _MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

class _StubMonkeyMuxService extends Fake implements MonkeyMuxService {
  _StubMonkeyMuxService(this.windows);

  final List<TmuxWindow> windows;

  @override
  Stream<TmuxWindowChangeEvent> watchWindowStatusChanges(
    SshSession session,
    String sessionName,
  ) => Stream<TmuxWindowChangeEvent>.multi((controller) {
    controller.add(TmuxWindowListEvent(windows));
  });
}

SshSession _session({
  required int connectionId,
  required int hostId,
  RemoteMuxBackend? backend = RemoteMuxBackend.monkeyMux,
  String? workspace,
  bool unnamedWorkspace = false,
}) =>
    SshSession(
        connectionId: connectionId,
        hostId: hostId,
        client: _MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'example.test',
          port: 22,
          username: 'dev',
        ),
      )
      ..remoteMuxBackend = backend
      ..remoteMuxSessionName = unnamedWorkspace
          ? null
          : workspace ??
                (backend == RemoteMuxBackend.monkeyMux ? 'main' : null);

class _Sessions extends ActiveSessionsNotifier {
  _Sessions(List<SshSession> sessions) : sessions = [...sessions];

  final List<SshSession> sessions;

  void replace(List<SshSession> next) {
    sessions
      ..clear()
      ..addAll(next);
    state = {
      for (final session in sessions)
        session.connectionId: SshConnectionState.connected,
    };
  }

  @override
  Map<int, SshConnectionState> build() => {
    for (final session in sessions)
      session.connectionId: SshConnectionState.connected,
  };

  @override
  SshSession? getSession(int connectionId) => sessions
      .where((session) => session.connectionId == connectionId)
      .firstOrNull;

  @override
  ActiveConnection? getActiveConnection(int connectionId) {
    final session = getSession(connectionId);
    if (session == null) return null;
    return ActiveConnection(
      connectionId: connectionId,
      hostId: session.hostId,
      state: SshConnectionState.connected,
      createdAt: DateTime(2026),
      config: session.config,
    );
  }

  void dropAll() => state = const {};
}

TmuxWindow _nativeWindow(String bridgeId) => TmuxWindow(
  index: 3,
  name: 'agent',
  isActive: false,
  nativeAcpBridgeId: bridgeId,
  nativeAcpProviderId: 'builtin:copilot-cli',
);

ProviderContainer _container({
  required _Sessions sessions,
  required FakeAcpSessionManager manager,
  required ConnectionBridgeLister lister,
  MonkeyMuxService? monkeyMux,
}) => ProviderContainer(
  overrides: [
    activeSessionsProvider.overrideWith(() => sessions),
    acpSessionManagerProvider.overrideWithValue(manager),
    allHostsProvider.overrideWith((ref) => Stream.value(const [])),
    connectionBridgeListerProvider.overrideWithValue(lister),
    monkeyMuxServiceProvider.overrideWithValue(
      monkeyMux ?? _StubMonkeyMuxService([_nativeWindow('bridge-1')]),
    ),
  ],
);

HostBridgeMetadata _read(ProviderContainer container) =>
    container.read(connectionBridgeMetadataProvider);

MonkeyMuxAcpBridgeMetadata _bridge({
  String id = 'bridge-1',
  String? providerId = 'builtin:copilot-cli',
  String? sessionId = 'session-1',
  String? sessionTitle,
  String provider = 'Copilot CLI',
  int pending = 0,
  int? permissions,
  int? inputs,
  String? permissionRef,
  String? inputRef,
  int inFlight = 0,
  int activeSubagents = 0,
  int clients = 0,
  DateTime? lastActivity,
}) => MonkeyMuxAcpBridgeMetadata(
  id: id,
  providerId: providerId,
  sessionId: sessionId,
  sessionTitle: sessionTitle,
  cwd: '/home/dev/project',
  provider: provider,
  commandHash: 'hash',
  state: MonkeyMuxAcpProviderState.running,
  clientCount: clients,
  pendingRequestCount: pending,
  pendingPermissionCount: permissions,
  pendingInputCount: inputs,
  permissionSessionRef: permissionRef,
  inputSessionRef: inputRef,
  inFlightTurnCount: inFlight,
  activeSubagentCount: activeSubagents,
  lastActivity: lastActivity ?? DateTime(2026, 1, 1, 12),
  startedAt: DateTime(2026),
  nextSequence: 1,
);

AcpPendingPermission _permission(
  DateTime at, {
  String key = 'r1',
  String sessionId = 'session-1',
  bool interaction = false,
}) => AcpPendingPermission(
  requestKey: key,
  isInteraction: interaction,
  sessionId: sessionId,
  toolCallId: 't1',
  options: const [],
  requestedAt: at,
);

/// Registers tests from connection_attention_provider_test.dart.
void registerPresentationProvidersConnectionAttentionProviderTests() {
  group('connection_attention_provider', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    group('buildWaitingOnYouItems', () {
      test(
        'lists each live decision once across forks, providers and hosts',
        () {
          final now = DateTime(2026);
          final shared = AcpSessionElicitation(
            requestKey: 'shared',
            requestedAt: now,
            request: AcpElicitationRequest.parse(
              const {
                'requestId': 1,
                'mode': 'form',
                'message': 'Private question',
                'requestedSchema': {
                  'type': 'object',
                  'properties': <String, Object?>{},
                },
              },
              formSupported: true,
              urlSupported: true,
            ),
          );
          final first = fakeAcpSession(
            pendingPermissions: [
              _permission(now),
              _permission(now, key: 'choice', interaction: true),
            ],
            pendingWrites: [
              AcpPendingWrite(
                requestKey: 'file',
                sessionId: 'session-1',
                path: '/private.txt',
                contentByteLength: 21,
                requestedAt: now,
              ),
            ],
            pendingElicitations: [shared],
          );
          final fork = fakeAcpSession(
            key: fakeAcpKey(acpSessionId: 'fork'),
            pendingElicitations: [shared],
          );
          final second = fakeAcpSession(
            key: fakeAcpKey(hostId: 2, providerId: 'builtin:codex'),
            pendingPermissions: [_permission(now)],
            awaitingElicitations: [
              AcpAwaitingElicitation(
                elicitationId: 'browser',
                url: 'https://example.test/private',
                acceptedAt: now,
              ),
            ],
          );
          final withAuth = buildWaitingOnYouItems(
            sessions: [first, fork.copyWith(pendingAuthentication: true)],
            bridges: HostBridgeMetadata.empty,
            connectedHosts: const {1},
            hostLabels: const {},
          );
          expect(
            withAuth.where((item) => item.key == fork.key).single.reason,
            AttentionReason.signIn,
          );
          final items = buildWaitingOnYouItems(
            sessions: [first, fork, second, second],
            bridges: HostBridgeMetadata({
              1: HostBridges(connectionId: 10, bridges: [_bridge(pending: 4)]),
            }),
            connectedHosts: const {1, 2},
            hostLabels: const {1: 'Alpha', 2: 'Beta'},
          );
          expect(
            items.map((item) => item.request?.kind),
            unorderedEquals([
              AcpDecisionKind.permission,
              AcpDecisionKind.permission,
              AcpDecisionKind.write,
              AcpDecisionKind.question,
              AcpDecisionKind.question,
              AcpDecisionKind.browser,
            ]),
          );
          expect(items.where((item) => item.hostLabel == 'Beta'), hasLength(2));
          expect(items.map((item) => item.identity).toSet(), hasLength(6));
          expect(items.map((item) => item.reason), [
            ...List.filled(3, AttentionReason.permission),
            ...List.filled(3, AttentionReason.input),
          ]);
          for (final item in items) {
            expect(item.chatLocation, isNot(contains('private')));
            expect(item.chatLocation, isNot(contains(item.request!.anchor)));
          }
        },
      );

      test('a mirrored question leaves a blocked child visible in either fork order', () {
        final shared = AcpSessionElicitation(
          requestKey: 'shared',
          requestedAt: DateTime(2026),
          request: AcpElicitationRequest.parse(
            const {
              'requestId': 1,
              'mode': 'form',
              'message': 'Choose',
              'requestedSchema': {
                'type': 'object',
                'properties': <String, Object?>{},
              },
            },
            formSupported: true,
            urlSupported: true,
          ),
        );
        final sibling = fakeAcpSession(pendingElicitations: [shared]);
        final blocked = sibling.copyWith(
          key: fakeAcpKey(acpSessionId: 'fork'),
          childStates: {
            'child': (
              status: 'requires_action',
              title: null,
              description: null,
              canCancel: false,
              stopping: false,
            ),
          },
        );
        for (final sessions in [
          [sibling, blocked],
          [blocked, sibling],
        ]) {
          final items = buildWaitingOnYouItems(
            sessions: sessions,
            bridges: HostBridgeMetadata.empty,
            connectedHosts: const {1},
            hostLabels: const {},
          );
          expect(items.map((item) => item.reason), [
            AttentionReason.input,
            AttentionReason.blocked,
          ]);
          expect(items.last.key, blocked.key);
        }
      });

      test(
        'host counts never resurrect closed sessions or multiply across forks',
        () {
          final retained = fakeAcpSession(
            key: fakeAcpKey(acpSessionId: 'fork'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          List<WaitingOnYouItem> items(List<AcpSessionState> sessions) =>
              buildWaitingOnYouItems(
                sessions: sessions,
                bridges: HostBridgeMetadata({
                  1: HostBridges(
                    connectionId: 10,
                    bridges: [_bridge(pending: 2, permissions: 1, inputs: 1)],
                  ),
                }),
                connectedHosts: const {1},
                hostLabels: const {},
              );
          final row = items([
            fakeAcpSession(status: AcpConnectionStatus.detached),
            retained,
          ]).single;
          expect(row.key, retained.key);
          expect(row.reported, isTrue);
          expect(row.alsoNeedsInput, isTrue);
          expect(row.request, isNull);
          for (final status in [
            AcpConnectionStatus.closed,
            AcpConnectionStatus.bridgeExpired,
            AcpConnectionStatus.providerExited,
            AcpConnectionStatus.reconnecting,
          ]) {
            expect(items([fakeAcpSession(status: status)]), isEmpty);
          }
        },
      );

      test('a retained write cannot claim a different fork’s question', () {
        final stale = fakeAcpSession(
          key: fakeAcpKey(acpSessionId: 'old'),
          status: AcpConnectionStatus.detached,
          pendingWrites: [
            AcpPendingWrite(
              requestKey: 'stale',
              sessionId: 'old',
              path: 'private',
              contentByteLength: 1,
              requestedAt: DateTime(2026),
            ),
          ],
        );
        final items = buildWaitingOnYouItems(
          sessions: [stale],
          connectedHosts: const {1},
          hostLabels: const {},
          bridges: HostBridgeMetadata({
            1: HostBridges(
              connectionId: 10,
              bridges: [_bridge(pending: 1, permissions: 0, inputs: 1)],
            ),
          }),
        );
        expect(items.single.key.acpSessionId, 'session-1');
        expect(items.single.reason, AttentionReason.input);
        expect(items.single.reported, isTrue);
      });

      test('lists blocked sessions on connected hosts only', () {
        final onB = fakeAcpSession(
          key: fakeAcpKey(hostId: 2, bridgeId: 'b2'),
          title: 'Fix the flaky test',
          pendingPermissions: [_permission(DateTime(2026, 1, 1, 11))],
        );
        final disconnected = fakeAcpSession(
          key: fakeAcpKey(hostId: 3, bridgeId: 'b3'),
          pendingPermissions: [_permission(DateTime(2026))],
        );
        final idle = fakeAcpSession(key: fakeAcpKey());

        final items = buildWaitingOnYouItems(
          sessions: [idle, onB, disconnected],
          bridges: HostBridgeMetadata.empty,
          connectedHosts: const {1, 2},
          hostLabels: const {2: 'Beta'},
        );

        expect(items, hasLength(1));
        final item = items.single;
        expect(item.reason, AttentionReason.permission);
        expect(item.key, onB.key);
        expect(item.hostLabel, 'Beta');
        expect(item.title, 'Fix the flaky test');
        expect(item.since, DateTime(2026, 1, 1, 11));
        expect(item.tracked, isTrue);
        expect(item.chatLocation, startsWith('/terminal/2?'));
        expect(Uri.parse(item.chatLocation).queryParameters['b'], 'b2');
        expect(Uri.parse(item.chatLocation).queryParameters['s'], 'session-1');
      });

      test(
        'adds host-reported requests for detached and untracked bridges',
        () {
          final detached = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'tracked'),
            status: AcpConnectionStatus.detached,
          );
          final bridges = HostBridgeMetadata(const {}).withHost(
            1,
            HostBridges(
              connectionId: 10,
              bridges: [
                _bridge(id: 'tracked', pending: 1),
                _bridge(
                  id: 'untracked',
                  sessionId: 'remote-session',
                  pending: 2,
                  lastActivity: DateTime(2026, 1, 1, 13),
                ),
                _bridge(id: 'no-session', sessionId: null, pending: 1),
                _bridge(id: 'quiet', sessionId: 'quiet-session'),
                // Another client is attached and answers its own requests.
                _bridge(
                  id: 'attached',
                  sessionId: 'elsewhere',
                  pending: 1,
                  clients: 1,
                ),
              ],
            ),
          );

          final items = buildWaitingOnYouItems(
            sessions: [detached],
            bridges: bridges,
            connectedHosts: const {1},
            hostLabels: const {1: 'Alpha'},
          );

          expect(items.map((item) => item.key.bridgeId), [
            'untracked',
            'tracked',
          ]);
          expect(
            items.map((item) => item.reason),
            everyElement(AttentionReason.hostRequest),
          );
          expect(items.first.tracked, isFalse);
          expect(items.first.key.acpSessionId, 'remote-session');
        },
      );

      group('forks sharing a bridge', () {
        HostBridgeMetadata reporting(MonkeyMuxAcpBridgeMetadata bridge) =>
            HostBridgeMetadata(const {})
                .withHost(1, HostBridges(connectionId: 10, bridges: [bridge]));
        List<WaitingOnYouItem> items(
          List<AcpSessionState> sessions,
          MonkeyMuxAcpBridgeMetadata bridge,
        ) => buildWaitingOnYouItems(
          sessions: sessions,
          bridges: reporting(bridge),
          connectedHosts: const {1},
          hostLabels: const {},
        );

        group('child owners', () {
          const child = (
            status: 'idle',
            title: null,
            description: null,
            canCancel: false,
            stopping: false,
          );
          final ref = MonkeyMuxAcpBridgeMetadata.sessionRef('child');
          final parent = fakeAcpSession().copyWith(
            childStates: {'child': child},
          );
          final detached = parent.copyWith(
            status: AcpConnectionStatus.detached,
            attached: false,
          );
          final sibling = fakeAcpSession(
            key: fakeAcpKey(acpSessionId: 'fork'),
            status: AcpConnectionStatus.detached,
          );

          AcpSessionState withCard(
            AcpSessionState session,
            bool question, {
            String id = 'child',
          }) => question
              ? session.copyWith(
                  pendingElicitations: [
                    AcpSessionElicitation(
                      requestKey: 'ask',
                      requestedAt: DateTime(2026),
                      request: AcpFormElicitation(
                        scope: AcpElicitationScope.session(id),
                        message: 'Choose',
                        schema: AcpElicitationSchema(fields: const []),
                      ),
                    ),
                  ],
                )
              : session.copyWith(
                  pendingPermissions: [
                    _permission(DateTime(2026), sessionId: id),
                  ],
                );

          MonkeyMuxAcpBridgeMetadata report(bool question, {int count = 1}) =>
              _bridge(
                sessionId: 'fork',
                pending: count,
                permissions: question ? 0 : count,
                inputs: question ? count : 0,
                permissionRef: question ? null : ref,
                inputRef: question ? ref : null,
              );

          for (final question in [false, true]) {
            final kind = question ? 'question' : 'permission';
            test('answering a live child $kind clears the old poll only', () {
              fakeAsync((async) {
                final pending = withCard(parent, question);
                final manager = FakeAcpSessionManager(
                  sessions: [pending, sibling],
                );
                var calls = 0;
                final container = _container(
                  sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
                  manager: manager,
                  lister: (_) async {
                    calls++;
                    return [report(question)];
                  },
                );
                final inbox = container.listen(waitingOnYouProvider, (_, _) {});
                async.elapse(Duration.zero);
                expect(
                  (inbox.read().items.single as WaitingOnYouItem).request,
                  AcpRequestFocus.pending(pending).single,
                );
                expect(inbox.read().unavailable, isEmpty);
                manager.emit(
                  AcpSessionManagerState(sessions: [parent, sibling]),
                );
                async.elapse(Duration.zero);
                expect(inbox.read().items, isEmpty);
                expect(inbox.read().unavailable, isEmpty);
                expect(calls, 1);

                // A fresh poll may represent another request even when every
                // wire field matches. An idle child alone cannot dismiss it.
                async.elapse(connectionAttentionPollInterval);
                expect(calls, 2);
                expect(inbox.read().unavailable, [
                  'Host 1 · requests unverified',
                ]);
                inbox.close();
                container.dispose();
                unawaited(manager.dispose());
              });
            });

            test('a detached child $kind routes only to its known parent', () {
              for (final owner in [
                detached,
                withCard(detached.copyWith(childStates: const {}), question),
              ]) {
                for (final sessions in [
                  [sibling, owner],
                  [owner, sibling],
                ]) {
                  final missing = <int>[];
                  final rows = buildWaitingOnYouItems(
                    sessions: sessions,
                    connectedHosts: const {1},
                    hostLabels: const {},
                    bridges: reporting(report(question, count: 2)),
                    onUnknownOwner: missing.add,
                  );
                  final row = rows.single;
                  expect(row.key, owner.key);
                  expect(row.reported, isTrue);
                  expect(row.request, isNull);
                  expect(
                    Uri.parse(row.chatLocation).queryParameters['s'],
                    'session-1',
                  );
                  expect(
                    row.reason,
                    question
                        ? AttentionReason.input
                        : AttentionReason.permission,
                  );
                  expect(missing, [
                    1,
                  ], reason: 'Only the oldest owner is confirmed.');
                }
              }
            });
          }

          test(
            'a child answered during a read leaves other work on the parent',
            () {
              fakeAsync((async) {
                final other = _permission(DateTime(2026), key: 'other');
                final owner = parent.copyWith(pendingPermissions: [other]);
                final pending = owner.copyWith(
                  pendingPermissions: [
                    ...withCard(parent, false).pendingPermissions,
                    other,
                  ],
                );
                final result = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
                final manager = FakeAcpSessionManager(sessions: [pending]);
                final container = _container(
                  sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
                  manager: manager,
                  lister: (_) => result.future,
                );
                final inbox = container.listen(waitingOnYouProvider, (_, _) {});
                async.elapse(Duration.zero);
                expect(inbox.read().items, hasLength(2));
                manager.emit(AcpSessionManagerState(sessions: [owner]));
                async.elapse(Duration.zero);
                result.complete([report(false, count: 2)]);
                async.elapse(Duration.zero);
                expect(
                  (inbox.read().items.single as WaitingOnYouItem).request,
                  AcpRequestFocus.permission(other),
                );
                expect(inbox.read().unavailable, isEmpty);
                inbox.close();
                container.dispose();
                unawaited(manager.dispose());
              });
            },
          );

          test('explicit session IDs outrank stale child associations', () {
            final direct = fakeAcpKey(acpSessionId: 'child');
            final explicit = sibling.copyWith(key: direct);
            for (final rows in [
              items([parent, explicit], report(false)),
              items(
                [parent, sibling],
                _bridge(
                  sessionId: 'child',
                  pending: 1,
                  permissions: 1,
                  permissionRef: ref,
                ),
              ),
              buildWaitingOnYouItems(
                sessions: [detached, sibling],
                connectedHosts: const {1},
                hostLabels: const {},
                bridges: reporting(report(true)),
                recentKeys: () => [direct],
              ),
            ]) {
              expect(rows.single.key, direct);
            }
          });

          test(
            'ambiguous and out-of-scope children leave other work intact',
            () {
              final other = sibling.copyWith(childStates: {'child': child});
              final live = fakeAcpSession(
                key: fakeAcpKey(acpSessionId: 'live'),
                pendingPermissions: [
                  _permission(DateTime(2026), sessionId: 'live'),
                ],
              );
              for (final forks in [
                [detached, other],
                [other, detached],
                [parent, other],
                [sibling],
                [detached.copyWith(key: fakeAcpKey(hostId: 2))],
                [detached.copyWith(key: fakeAcpKey(bridgeId: 'other'))],
                [detached.copyWith(key: fakeAcpKey(providerId: 'other'))],
              ]) {
                final missing = <int>[];
                final rows = buildWaitingOnYouItems(
                  sessions: [live, ...forks],
                  connectedHosts: const {1, 2},
                  hostLabels: const {},
                  bridges: reporting(report(false, count: 2)),
                  onUnknownOwner: missing.add,
                );
                expect(rows.single.key, live.key);
                expect(missing, [1]);
              }
            },
          );

          test(
            'a change of child identity invalidates the inbox without a poll',
            () {
              fakeAsync((async) {
                final manager = FakeAcpSessionManager(
                  sessions: [detached, sibling],
                );
                var calls = 0;
                final container = _container(
                  sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
                  manager: manager,
                  lister: (_) async {
                    calls++;
                    return [report(true)];
                  },
                );
                final inbox = container.listen(waitingOnYouProvider, (_, _) {});
                void check(AcpSessionState owner, {required bool known}) {
                  manager.emit(
                    AcpSessionManagerState(sessions: [owner, sibling]),
                  );
                  async.elapse(Duration.zero);
                  expect(inbox.read().items, hasLength(known ? 1 : 0));
                  expect(inbox.read().unavailable, hasLength(known ? 0 : 1));
                  expect(calls, 1);
                }

                async.elapse(Duration.zero);
                check(detached, known: true);
                final changed = detached.copyWith(
                  childStates: {'another': child},
                );
                check(changed, known: false);
                check(withCard(changed, true), known: true);
                check(withCard(changed, true, id: 'another'), known: false);
                inbox.close();
                container.dispose();
                unawaited(manager.dispose());
              });
            },
          );
        });

        test(
          'a live mirrored question exhausts the report before owner lookup',
          () {
            final question = AcpSessionElicitation(
              requestKey: 'shared',
              requestedAt: DateTime(2026),
              request: AcpElicitationRequest.parse(
                const {
                  'requestId': 1,
                  'mode': 'form',
                  'message': 'Choose',
                  'requestedSchema': {
                    'type': 'object',
                    'properties': <String, Object?>{},
                  },
                },
                formSupported: true,
                urlSupported: true,
              ),
            );
            final a = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'a'),
              status: AcpConnectionStatus.detached,
              pendingElicitations: [question],
            );
            final b = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'b'),
              pendingElicitations: [question],
            );
            final legacy = buildWaitingOnYouItems(
              sessions: [a, b],
              connectedHosts: const {1},
              hostLabels: const {},
              bridges: reporting(_bridge(pending: 1, clients: 1)),
              onUnknownOwner: (_) =>
                  fail('the legacy report is already covered'),
            );
            expect(legacy.single.key, b.key);
            for (final id in ['a', 'unknown']) {
              final result = buildWaitingOnYouItems(
                sessions: [a, b],
                connectedHosts: const {1},
                hostLabels: const {},
                bridges: reporting(
                  _bridge(
                    pending: 1,
                    permissions: 0,
                    inputs: 1,
                    clients: 1,
                    inputRef: MonkeyMuxAcpBridgeMetadata.sessionRef(id),
                  ),
                ),
                onUnknownOwner: (_) => fail('already shown on the live fork'),
                recentKeys: () => fail('no unmatched request to look up'),
              );
              expect(result.single.key, b.key);
              expect(result.single.request, AcpRequestFocus.question(question));
            }
            final c = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'c'),
              status: AcpConnectionStatus.detached,
              pendingElicitations: [
                AcpSessionElicitation(
                  requestKey: 'private-c',
                  requestedAt: DateTime(2026),
                  request: AcpElicitationRequest.parse(
                    const {
                      'sessionId': 'c',
                      'mode': 'form',
                      'message': 'Choose',
                      'requestedSchema': {
                        'type': 'object',
                        'properties': <String, Object?>{},
                      },
                    },
                    formSupported: true,
                    urlSupported: true,
                  ),
                ),
              ],
            );
            for (final id in ['a', 'unknown', 'c']) {
              final missing = <int>[];
              final two = buildWaitingOnYouItems(
                sessions: [a, b, c],
                connectedHosts: const {1},
                hostLabels: const {},
                bridges: reporting(
                  _bridge(
                    pending: 2,
                    permissions: 0,
                    inputs: 2,
                    clients: 1,
                    inputRef: MonkeyMuxAcpBridgeMetadata.sessionRef(id),
                  ),
                ),
                onUnknownOwner: missing.add,
              );
              // A mirrored card never opens A twice. C only becomes a safe
              // tap when the report names it. Otherwise show the remainder.
              if (id == 'c') {
                expect(
                  two.map((item) => item.key),
                  unorderedEquals([b.key, c.key]),
                );
                expect(missing, isEmpty);
              } else {
                expect(two.single.key, b.key);
                expect(missing, [1]);
              }
            }
          },
        );

        test(
          'stale retained card counts cannot consume a sibling approval',
          () {
            AcpSessionState detached(String id, int count) => fakeAcpSession(
              key: fakeAcpKey(acpSessionId: id),
              status: AcpConnectionStatus.detached,
              pendingPermissions: [
                for (var i = 0; i < count; i++)
                  _permission(DateTime(2026), key: '$id-$i'),
              ],
            );
            final a = detached('a', 3);
            final b = detached('b', 1);
            final report = _bridge(
              pending: 2,
              permissions: 2,
              inputs: 0,
              permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef('a'),
            );
            final missing = <int>[];
            List<WaitingOnYouItem> rows(List<AcpSessionState> sessions) =>
                buildWaitingOnYouItems(
                  sessions: sessions,
                  bridges: reporting(report),
                  connectedHosts: const {1},
                  hostLabels: const {},
                  onUnknownOwner: missing.add,
                );
            for (final sessions in [
              [a, b],
              [a],
              [detached('a', 2)],
            ]) {
              missing.clear();
              expect(rows(sessions).single.key, a.key);
              expect(missing, [
                1,
              ], reason: 'The second owner cannot be inferred from counts.');
            }
            final live = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'live'),
              pendingPermissions: [_permission(DateTime(2026), key: 'later')],
            );
            final reported = items(
              [live, a],
              _bridge(
                pending: 1,
                permissions: 1,
                inputs: 0,
                clients: 1,
                permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef('a'),
              ),
            );
            expect(
              reported.map((item) => item.key),
              unorderedEquals([live.key, a.key]),
            );
          },
        );

        test(
          'a live question and detached permission resolve independently',
          () {
            final question = AcpSessionElicitation(
              requestKey: 'ask',
              requestedAt: DateTime(2026),
              request: AcpElicitationRequest.parse(
                const {
                  'sessionId': 'fork-b',
                  'mode': 'form',
                  'message': 'Pick one',
                  'requestedSchema': {
                    'type': 'object',
                    'properties': <String, Object?>{},
                  },
                },
                formSupported: true,
                urlSupported: true,
              ),
            );
            final a = fakeAcpSession(
              key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
              status: AcpConnectionStatus.detached,
              pendingPermissions: [_permission(DateTime(2026))],
            );
            final b = fakeAcpSession(
              key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-b'),
              pendingElicitations: [question],
            );
            MonkeyMuxAcpBridgeMetadata report(int permissions, int inputs) =>
                _bridge(
                  id: 'shared',
                  sessionId: 'fork-b',
                  clients: 1,
                  pending: permissions + inputs,
                  permissions: permissions,
                  inputs: inputs,
                );
            expect(items([b, a], report(1, 1)).map((item) => item.key), [
              a.key,
              b.key,
            ]);
            expect(items([b, a], report(0, 1)).single.key, b.key);
            expect(
              items([
                b.copyWith(pendingElicitations: []),
                a,
              ], report(1, 0)).single.key,
              a.key,
            );
            // The helper can identify both detached owners even with no retained cards.
            final detachedB = b.copyWith(
              status: AcpConnectionStatus.detached,
              pendingElicitations: [],
              attached: false,
            );
            final detachedA = a.copyWith(pendingPermissions: []);
            final both = items(
              [detachedB, detachedA],
              _bridge(
                id: 'shared',
                sessionId: 'fork-b',
                pending: 2,
                permissions: 1,
                inputs: 1,
                permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef('fork-a'),
                inputRef: MonkeyMuxAcpBridgeMetadata.sessionRef('fork-b'),
              ),
            );
            expect(both.map((item) => item.key), [a.key, b.key]);
            expect(
              both.every((item) => item.reported && !item.alsoNeedsInput),
              isTrue,
            );
          },
        );

        for (final question in [false, true]) {
          test('a live ${question ? 'question' : 'permission'} only consumes '
              'one of two requests of the same kind', () {
            AcpSessionState fork(String id, AcpConnectionStatus status) =>
                fakeAcpSession(
                  key: fakeAcpKey(acpSessionId: id),
                  status: status,
                  pendingPermissions: [
                    if (!question) _permission(DateTime(2026), key: id),
                  ],
                  pendingElicitations: [
                    if (question)
                      AcpSessionElicitation(
                        requestKey: id,
                        requestedAt: DateTime(2026),
                        request: AcpElicitationRequest.parse(
                          {
                            'sessionId': id,
                            'mode': 'form',
                            'message': 'Choose',
                            'requestedSchema': const {
                              'type': 'object',
                              'properties': <String, Object?>{},
                            },
                          },
                          formSupported: true,
                          urlSupported: true,
                        ),
                      ),
                  ],
                );
            final live = fork('live', AcpConnectionStatus.ready);
            final detached = fork('detached', AcpConnectionStatus.detached);
            final missing = <int>[];
            List<WaitingOnYouItem> rows(String owner, int count) {
              final ref = MonkeyMuxAcpBridgeMetadata.sessionRef(owner);
              missing.clear();
              return buildWaitingOnYouItems(
                sessions: [live, detached],
                connectedHosts: const {1},
                hostLabels: const {},
                bridges: reporting(
                  _bridge(
                    sessionId: 'live',
                    clients: 1,
                    pending: count,
                    permissions: question ? 0 : count,
                    inputs: question ? count : 0,
                    permissionRef: question ? null : ref,
                    inputRef: question ? ref : null,
                  ),
                ),
                onUnknownOwner: missing.add,
              );
            }

            expect(rows('live', 2).single.key, live.key);
            expect(missing, [1]);
            final both = rows('detached', 2);
            expect(
              both.map((item) => item.key),
              unorderedEquals([live.key, detached.key]),
            );
            expect(both.singleWhere((item) => item.reported).key, detached.key);
            expect(missing, isEmpty);
            expect(rows('live', 1).single.key, live.key);
            expect(missing, isEmpty);
          });
        }

        test(
          'a file-only report never chooses an arbitrary retained write',
          () {
            AcpSessionState writer(String id) => fakeAcpSession(
              key: fakeAcpKey(acpSessionId: id),
              status: AcpConnectionStatus.detached,
              pendingWrites: [
                AcpPendingWrite(
                  requestKey: id,
                  sessionId: id,
                  path: 'private',
                  contentByteLength: 1,
                  requestedAt: DateTime(2026),
                ),
              ],
            );
            final a = writer('a');
            final b = writer('b');
            for (final sessions in [
              [a, b],
              [b, a],
            ]) {
              final missing = <int>[];
              final listed = buildWaitingOnYouItems(
                sessions: sessions,
                bridges: reporting(
                  _bridge(pending: 2, permissions: 0, inputs: 0),
                ),
                connectedHosts: const {1},
                hostLabels: const {},
                onUnknownOwner: missing.add,
              );
              expect(listed, isEmpty);
              expect(missing, [1]);
            }
          },
        );

        test(
          'same count and oldest owner cannot certify a replaced sibling',
          () {
            final a = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'a'),
              status: AcpConnectionStatus.detached,
              pendingPermissions: [_permission(DateTime(2026), key: 'a')],
            );
            final b = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'b'),
              status: AcpConnectionStatus.detached,
              pendingPermissions: [_permission(DateTime(2026), key: 'b')],
            );
            // The second request might now be on C. Only A is confirmed.
            for (final sessions in [
              [a, b],
              [b, a],
            ]) {
              final missing = <int>[];
              final listed = buildWaitingOnYouItems(
                sessions: sessions,
                bridges: reporting(
                  _bridge(
                    sessionId: 'a',
                    pending: 2,
                    permissions: 2,
                    inputs: 0,
                    permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef('a'),
                  ),
                ),
                connectedHosts: const {1},
                hostLabels: const {},
                onUnknownOwner: missing.add,
              );
              expect(listed.single.key, a.key);
              expect(missing, [1]);
            }
          },
        );

        test(
          'a typed host permission leaves room for a detached file write',
          () {
            final a = fakeAcpSession(status: AcpConnectionStatus.detached);
            final b = fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'writer'),
              status: AcpConnectionStatus.detached,
              pendingWrites: [
                AcpPendingWrite(
                  requestKey: 'write',
                  sessionId: 'writer',
                  path: 'private',
                  contentByteLength: 1,
                  requestedAt: DateTime(2026),
                ),
              ],
            );
            MonkeyMuxAcpBridgeMetadata report(int count) => _bridge(
              pending: count,
              permissions: 1,
              inputs: 0,
              permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef(
                a.key.acpSessionId,
              ),
            );
            expect(
              items([a, b], report(2)).map((item) => item.key),
              unorderedEquals([a.key, b.key]),
            );
            expect(items([a, b], report(1)).single.key, a.key);
          },
        );

        test('retained interaction permissions remain questions', () {
          final session = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [
              _permission(DateTime(2026), interaction: true),
            ],
          );
          for (final report in [
            _bridge(id: 'shared', pending: 1, permissions: 1, inputs: 0),
            _bridge(id: 'shared', pending: 1),
          ]) {
            final result = items([session], report);
            expect(result.single.key, session.key);
            expect(result.single.reason, AttentionReason.input);
          }
          // Go counts interactions as request_permission. An input-only
          // report is a new elicitation, not the retained interaction.
          final input = items(
            [session],
            _bridge(
              id: 'shared',
              sessionId: 'fork-b',
              pending: 1,
              permissions: 0,
              inputs: 1,
            ),
          );
          expect(input.single.key.acpSessionId, 'fork-b');
        });

        test('an accepted browser step cannot claim a new host question', () {
          final accepted = DateTime(2026);
          final live = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
            awaitingElicitations: [
              AcpAwaitingElicitation(
                elicitationId: 'browser',
                url: 'https://example.test/step',
                sessionId: 'fork-a',
                acceptedAt: accepted,
              ),
            ],
          );
          final detached = live.copyWith(
            status: AcpConnectionStatus.detached,
            attached: false,
          );
          final quiet = _bridge(id: 'shared');
          expect(items([live], quiet).single.since, accepted);
          expect(items([detached], quiet), isEmpty);
          final report = _bridge(
            id: 'shared',
            sessionId: 'fork-b',
            pending: 1,
            permissions: 0,
            inputs: 1,
          );
          final question = items([detached], report).single;
          expect(question.key.acpSessionId, 'fork-b');
          expect(question.reason, AttentionReason.input);
          expect(question.since, report.lastActivity);
          expect(question.request, isNull);
        });

        test('a tracked fork does not hide an untracked sibling', () {
          final tracked = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
            status: AcpConnectionStatus.detached,
          );
          final listed = items([
            tracked,
          ], _bridge(id: 'shared', sessionId: 'fork-b', pending: 1));
          expect(listed, hasLength(1));
          expect(listed.single.key.acpSessionId, 'fork-b');
          expect(listed.single.tracked, isFalse);
        });

        test('a tracked fork that lists the request takes it alone', () {
          final tracked = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final listed = items([
            tracked,
          ], _bridge(id: 'shared', sessionId: 'fork-b', pending: 1));
          expect(listed.map((item) => item.key.acpSessionId), ['fork-a']);
        });

        test('a detached fork waits while a live sibling holds the client', () {
          final live = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-b'),
          );
          final detached = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'shared', acpSessionId: 'fork-a'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final listed = items(
            [live, detached],
            _bridge(id: 'shared', sessionId: 'fork-b', pending: 1, clients: 1),
          );
          expect(listed.map((item) => item.key.acpSessionId), ['fork-a']);
          expect(listed.single.reason, AttentionReason.permission);

          final blocked = live.copyWith(
            childStates: {
              'child': (
                status: 'requires_action',
                title: null,
                description: null,
                canCancel: false,
                stopping: false,
              ),
            },
          );
          final both = items(
            [blocked, detached],
            _bridge(
              id: 'shared',
              sessionId: 'fork-b',
              clients: 1,
              pending: 1,
              permissions: 1,
              inputs: 0,
            ),
          );
          expect(both.map((item) => (item.key, item.reason)), [
            (detached.key, AttentionReason.permission),
            (blocked.key, AttentionReason.blocked),
          ]);
        });
      });

      test('a session whose transport failed still surfaces new requests', () {
        final failed = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'b1'),
          status: AcpConnectionStatus.failed,
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.transport,
            message: 'The agent connection failed.',
          ),
        );
        final listed = buildWaitingOnYouItems(
          sessions: [failed],
          bridges: HostBridgeMetadata(const {}).withHost(
            1,
            HostBridges(
              connectionId: 10,
              bridges: [_bridge(id: 'b1', pending: 1)],
            ),
          ),
          connectedHosts: const {1},
          hostLabels: const {},
        );
        expect(listed.single.key, failed.key);
        expect(listed.single.tracked, isTrue);
        expect(listed.single.reason, AttentionReason.hostRequest);
      });

      test('a detached request answered elsewhere leaves the list', () {
        final detached = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'b1'),
          status: AcpConnectionStatus.detached,
          pendingPermissions: [_permission(DateTime(2026))],
        );
        List<WaitingOnYouItem> items(int pending) => buildWaitingOnYouItems(
          sessions: [detached],
          bridges: HostBridgeMetadata(const {}).withHost(
            1,
            HostBridges(
              connectionId: 10,
              bridges: [_bridge(id: 'b1', pending: pending)],
            ),
          ),
          connectedHosts: const {1},
          hostLabels: const {},
        );
        expect(items(1).single.reason, AttentionReason.permission);
        expect(items(0), isEmpty);
      });

      test('a detached request whose agent was stopped elsewhere leaves', () {
        final detached = fakeAcpSession(
          key: fakeAcpKey(bridgeId: 'b1'),
          status: AcpConnectionStatus.detached,
          pendingPermissions: [_permission(DateTime(2026))],
        );
        List<WaitingOnYouItem> items(HostBridgeMetadata bridges) =>
            buildWaitingOnYouItems(
              sessions: [detached],
              bridges: bridges,
              connectedHosts: const {1},
              hostLabels: const {},
            );
        // The stopped bridge no longer appears in `acp list`.
        expect(
          items(
            HostBridgeMetadata(const {})
                .withHost(1, HostBridges(connectionId: 10, bridges: const [])),
          ),
          isEmpty,
        );
        // Before the first poll after returning, retained requests are not
        // claimed either; they may have been answered meanwhile.
        expect(items(HostBridgeMetadata.empty), isEmpty);
      });

      test('orders permission before sign-in, then most recent first', () {
        AcpSessionState waiting(String bridgeId, DateTime at) => fakeAcpSession(
          key: fakeAcpKey(bridgeId: bridgeId),
          lastActivityAt: at,
          pendingPermissions: [_permission(at)],
        );
        final items = buildWaitingOnYouItems(
          sessions: [
            fakeAcpSession(
              key: fakeAcpKey(bridgeId: 'auth'),
              status: AcpConnectionStatus.authenticationRequired,
              lastActivityAt: DateTime(2027),
            ),
            waiting('older', DateTime(2026)),
            waiting('newer', DateTime(2026, 6)),
          ],
          bridges: HostBridgeMetadata.empty,
          connectedHosts: const {1},
          hostLabels: const {},
        );
        expect(items.map((item) => item.key.bridgeId), [
          'newer',
          'older',
          'auth',
        ]);
        expect(items.last.reason, AttentionReason.signIn);
        expect(items.first.hostLabel, 'Host 1');
      });

      test('uses bridge sessionTitle for unattached custom bridges', () {
        final items = buildWaitingOnYouItems(
          sessions: const [],
          bridges: HostBridgeMetadata(const {}).withHost(
            1,
            HostBridges(
              connectionId: 10,
              bridges: [
                _bridge(
                  id: 'bridge-any',
                  providerId: 'any-agent',
                  provider: 'Any agent',
                  sessionTitle: 'Fix UI Alignment And Reconnect State',
                  pending: 1,
                ),
              ],
            ),
          ),
          connectedHosts: const {1},
          hostLabels: const {1: 'mac-mini-pro'},
        );
        expect(items, hasLength(1));
        expect(items.single.title, 'Fix UI Alignment And Reconnect State');
        expect(items.single.providerLabel, 'Any agent');
      });
    });

    group('resolveWaitingOnYouLocation', () {
      WaitingOnYouItem untracked() => buildWaitingOnYouItems(
        sessions: const [],
        bridges: HostBridgeMetadata(const {}).withHost(
          1,
          HostBridges(connectionId: 10, bridges: [_bridge(pending: 1)]),
        ),
        connectedHosts: const {1},
        hostLabels: const {},
      ).single;

      test('opens the workspace whose window hosts the bridge', () async {
        final polled = _session(connectionId: 10, hostId: 1)
          ..remoteMuxSessionName = 'a';
        final owner = _session(connectionId: 11, hostId: 1)
          ..remoteMuxSessionName = 'b';
        final location = Uri.parse(
          (await resolveWaitingOnYouLocation(
            untracked(),
            sessions: [polled, owner],
            listWindows: (session, workspace) async =>
                workspace == 'b' ? [_nativeWindow('bridge-1')] : const [],
          ))!,
        );
        expect(location.path, '/terminal/1');
        expect(location.queryParameters, {
          'connectionId': '11',
          'tmuxSession': 'b',
          'tmuxWindow': '3',
          'p': 'builtin:copilot-cli',
          'b': 'bridge-1',
          's': 'session-1',
        });
      });

      test(
        'falls back to the host terminal route when no window hosts the bridge',
        () async {
          final location = Uri.parse(
            (await resolveWaitingOnYouLocation(
              untracked(),
              sessions: [
                _session(connectionId: 10, hostId: 1)
                  ..remoteMuxSessionName = 'a',
              ],
              listWindows: (session, workspace) async => const [],
            ))!,
          );
          expect(location.path, '/terminal/1');
          expect(location.queryParameters, {
            'p': 'builtin:copilot-cli',
            'b': 'bridge-1',
            's': 'session-1',
          });
        },
      );

      test(
        'a workspace switch while another lookup is pending cancels the route',
        () async {
          final first = _session(connectionId: 10, hostId: 1);
          final owner = _session(
            connectionId: 11,
            hostId: 1,
            workspace: 'side',
          );
          final gate = Completer<List<TmuxWindow>>();
          final location = resolveWaitingOnYouLocation(
            untracked(),
            sessions: [first, owner],
            listWindows: (session, workspace) async =>
                session == first ? gate.future : [_nativeWindow('bridge-1')],
          );
          await pumpEventQueue();
          owner.remoteMuxSessionName = 'main';
          gate.complete([]);
          expect(await location, isNull);
        },
      );

      test('a tracked session also resolves to the hosting connection and MonkeyMux window', () async {
        final item = buildWaitingOnYouItems(
          sessions: [
            fakeAcpSession(pendingPermissions: [_permission(DateTime(2026))]),
          ],
          bridges: HostBridgeMetadata.empty,
          connectedHosts: const {1},
          hostLabels: const {},
        ).single;
        final polled = _session(connectionId: 10, hostId: 1)
          ..remoteMuxSessionName = 'a';
        final owner = _session(connectionId: 11, hostId: 1)
          ..remoteMuxSessionName = 'b';
        final location = Uri.parse(
          (await resolveWaitingOnYouLocation(
            item,
            sessions: [polled, owner],
            listWindows: (session, workspace) async => workspace == 'b'
                ? [
                    TmuxWindow(
                      index: 2,
                      id: '@4',
                      name: 'agent',
                      isActive: false,
                      nativeAcpBridgeId: item.key.bridgeId,
                      nativeAcpProviderId: item.key.providerId,
                    ),
                  ]
                : const [],
          ))!,
        );
        expect(location.path, '/terminal/1');
        expect(location.queryParameters, {
          'connectionId': '11',
          'tmuxSession': 'b',
          'tmuxWindow': '2',
          'tmuxWindowId': '@4',
          'p': item.key.providerId,
          'b': item.key.bridgeId,
          's': item.key.acpSessionId,
        });
      });
    });

    test('a change in attached clients is a change in the snapshot', () {
      HostBridges host(int clients) => HostBridges(
        connectionId: 10,
        bridges: [_bridge(pending: 1, clients: clients)],
      );
      expect(host(0), host(0));
      expect(host(0), isNot(host(1)));
    });

    test('a subagent stopping changes the bridge snapshot and the digest', () {
      HostBridges host(int subagents) => HostBridges(
        connectionId: 10,
        bridges: [_bridge(activeSubagents: subagents)],
      );
      expect(host(1), isNot(host(0)));

      // The prompt already returned; only the subagent's state changes.
      AcpSessionState session(String status) => fakeAcpSession().copyWith(
        childStates: {
          'child-1': (
            status: status,
            title: null,
            description: null,
            canCancel: false,
            stopping: false,
          ),
        },
      );
      expect(
        AcpSessionsDigest.forWaitingOnYou([session('running')]),
        isNot(AcpSessionsDigest.forWaitingOnYou([session('idle')])),
      );
      final blocked = session('requires_action');
      expect(
        AcpSessionsDigest.forWaitingOnYou([session('running')]),
        isNot(AcpSessionsDigest.forWaitingOnYou([blocked])),
      );
      List<WaitingOnYouItem> items(AcpSessionState s) => buildWaitingOnYouItems(
        sessions: [s],
        bridges: HostBridgeMetadata.empty,
        connectedHosts: const {1},
        hostLabels: const {},
      );
      expect(items(blocked).single.reason, AttentionReason.blocked);
      expect(items(session('running')), isEmpty);
      expect(
        items(
          blocked.copyWith(pendingPermissions: [_permission(DateTime(2026))]),
        ).single.reason,
        AttentionReason.permission,
      );
    });

    group('connectionBridgeMetadataProvider', () {
      test('polls connected MonkeyMux hosts once per interval', () {
        fakeAsync((async) {
          final monkeyMux = _session(connectionId: 10, hostId: 1);
          final plainShell = _session(
            connectionId: 20,
            hostId: 2,
            backend: null,
          );
          final sessions = _Sessions([monkeyMux, plainShell]);
          final manager = FakeAcpSessionManager();
          final polled = <int>[];
          var pending = 1;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              polled.add(session.connectionId);
              return [_bridge(pending: pending)];
            },
          );
          final subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async.flushMicrotasks();

          expect(polled, [10], reason: 'Plain shells are never probed.');
          expect(
            _read(container).bridge(1, 'bridge-1')?.pendingRequestCount,
            1,
          );

          pending = 0;
          async.elapse(connectionAttentionPollInterval);
          expect(polled, [10, 10]);
          expect(
            _read(container).bridge(1, 'bridge-1')?.pendingRequestCount,
            0,
          );

          sessions.dropAll();
          async.elapse(connectionAttentionPollInterval);
          expect(polled, [10, 10], reason: 'Disconnected hosts drop out.');
          expect(_read(container).hosts, isEmpty);

          subscription.close();
          async.elapse(connectionAttentionPollInterval * 3);
          expect(polled, [10, 10], reason: 'Polling stops with its watchers.');
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('a watcher rebuilt by each result does not trigger extra polls', () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager();
          var calls = 0;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              calls++;
              if (calls > 20) throw StateError('poll loop');
              // A running agent's activity time moves on every read.
              return [
                _bridge(
                  lastActivity: DateTime.fromMillisecondsSinceEpoch(calls),
                ),
              ];
            },
          );
          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          for (var tick = 0; tick < 50; tick++) {
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 20));
          }
          expect(calls, 1);
          async.elapse(connectionAttentionPollInterval);
          expect(calls, 2);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test(
        'an unchanged report becomes actionable again once per inbox visit',
        () {
          fakeAsync((async) {
            final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
            final manager = FakeAcpSessionManager();
            final pending = _bridge(pending: 1);
            var calls = 0;
            final container = _container(
              sessions: sessions,
              manager: manager,
              lister: (_) async {
                calls++;
                return [pending];
              },
            );
            final shared = container.listen(
              connectionBridgeMetadataProvider,
              (_, _) {},
            );
            var inbox = container.listen(waitingOnYouProvider, (_, _) {});
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(calls, 1);
            expect(inbox.read().items, hasLength(1));
            final cached = shared.read();
            inbox.close();
            async.elapse(const Duration(milliseconds: 250));

            inbox = container.listen(waitingOnYouProvider, (_, _) {});
            expect(inbox.read().items, isEmpty);
            expect(shared.read(), same(cached));
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(inbox.read().items, hasLength(1));
            expect(calls, 2);
            async.elapse(connectionAttentionPollInterval * 2);
            expect(calls, 4);

            inbox.close();
            shared.close();
            container.dispose();
            unawaited(manager.dispose());
          });
        },
      );

      test(
        'a visible subscription and inbox returning together share one refresh',
        () {
          fakeAsync((async) {
            final manager = FakeAcpSessionManager();
            final pending = _bridge(pending: 1);
            var calls = 0;
            final container = _container(
              sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
              manager: manager,
              lister: (_) async {
                calls++;
                return [pending];
              },
            );
            var inbox = container.listen(waitingOnYouProvider, (_, _) {});
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            final cached = _read(container).hosts[1]!;
            expect(calls, 1);
            inbox.close();
            async.elapse(const Duration(milliseconds: 250));

            // The shared worker is retained but no visible reader remains.
            // Another surface resumes it before the inbox mounts in this turn.
            final visible = container.listen(
              connectionBridgeMetadataProvider,
              (_, _) {},
            );
            inbox = container.listen(waitingOnYouProvider, (_, _) {});
            expect(visible.read().hosts[1], same(cached));
            expect(inbox.read().items, isEmpty);
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(calls, 2);
            expect(visible.read().hosts[1]!.generation, cached.generation + 1);
            expect(inbox.read().items, hasLength(1));
            async.elapse(connectionAttentionPollInterval);
            expect(calls, 3);

            inbox.close();
            visible.close();
            container.dispose();
            unawaited(manager.dispose());
          });
        },
      );

      test('stops polling without watchers but keeps the snapshot briefly', () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager();
          var calls = 0;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              calls++;
              return [_bridge(pending: 1)];
            },
          );
          var subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async.flushMicrotasks();
          expect(calls, 1);

          subscription.close();
          async.elapse(connectionAttentionPollInterval * 2);
          expect(calls, 1);
          expect(_read(container).hosts, contains(1));

          subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async.flushMicrotasks();
          expect(calls, 2, reason: 'A returning watcher refreshes at once.');

          subscription.close();
          async
            ..elapse(
              connectionAttentionRetainAfterHidden + const Duration(seconds: 2),
            )
            ..flushMicrotasks();
          subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          expect(
            subscription.read().hosts,
            isEmpty,
            reason: 'The snapshot is dropped after the grace period.',
          );
          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test(
        'a poll started before opening chat cannot restore resolved work',
        () {
          fakeAsync((async) {
            final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
            final manager = FakeAcpSessionManager();
            final old = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
            var calls = 0;
            final container = _container(
              sessions: sessions,
              manager: manager,
              monkeyMux: _StubMonkeyMuxService([
                _nativeWindow('original'),
                _nativeWindow('new'),
              ]),
              lister: (_) async {
                calls++;
                if (calls == 2) return old.future;
                return [
                  _bridge(id: calls == 1 ? 'original' : 'new', pending: 1),
                ];
              },
            );
            var watcher = container.listen(waitingOnYouProvider, (_, _) {});
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(watcher.read().items, hasLength(1));
            async.elapse(connectionAttentionPollInterval);
            watcher.close();
            async.elapse(const Duration(milliseconds: 200));
            watcher = container.listen(waitingOnYouProvider, (_, _) {});
            expect(watcher.read().items, isEmpty);
            expect(_read(container).bridge(1, 'original'), isNotNull);
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(calls, 2);
            old.complete([_bridge(id: 'original', pending: 1)]);
            async
              ..flushMicrotasks()
              ..elapse(Duration.zero);
            expect(calls, 3);
            final row = watcher.read().items.single as WaitingOnYouItem;
            expect(row.key.bridgeId, 'new');
            watcher.close();
            container.dispose();
            unawaited(manager.dispose());
          });
        },
      );

      test('drops a failing host and backs off its retries', () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager();
          var fail = false;
          var calls = 0;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              calls++;
              if (fail) throw StateError('channel closed');
              return [_bridge(pending: 1)];
            },
          );
          final subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async.flushMicrotasks();
          expect(_read(container).hosts, contains(1));

          fail = true;
          // Failed attempts at 5 s, 10 s, 20 s and 40 s: retries wait 1, 2 and
          // 4 intervals rather than reopening a channel every five seconds.
          async.elapse(connectionAttentionPollInterval);
          expect(_read(container).hosts, isEmpty);
          expect(calls, 2);
          async.elapse(connectionAttentionPollInterval * 6);
          expect(calls, 4);
          async.elapse(connectionAttentionPollInterval);
          expect(calls, 5);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test(
        'a new host leaves the others on their polling and retry schedule',
        () {
          fakeAsync((async) {
            final a = _session(connectionId: 10, hostId: 1);
            final b = _session(connectionId: 20, hostId: 2);
            final sessions = _Sessions([a]);
            final manager = FakeAcpSessionManager();
            final calls = <int>[];
            final container = _container(
              sessions: sessions,
              manager: manager,
              lister: (session) async {
                calls.add(session.connectionId);
                if (identical(session, a)) throw StateError('closed');
                return [];
              },
            );
            final subscription = container.listen(
              connectionBridgeMetadataProvider,
              (_, _) {},
            );
            async
              ..flushMicrotasks()
              ..elapse(connectionAttentionPollInterval);
            expect(calls, [10, 10]);
            sessions.replace([a, b]);
            async.flushMicrotasks();
            expect(calls, [10, 10, 20]);
            sessions.replace([a, b, _session(connectionId: 21, hostId: 2)]);
            async.flushMicrotasks();
            expect(calls, [10, 10, 20], reason: 'One target per host.');
            async.elapse(connectionAttentionPollInterval);
            expect(calls, [10, 10, 20, 20], reason: 'A is backing off.');
            async.elapse(connectionAttentionPollInterval);
            expect(calls, [10, 10, 20, 20, 10, 20]);
            subscription.close();
            container.dispose();
            unawaited(manager.dispose());
          });
        },
      );

      test('a replacement connection does not inherit the backoff', () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager();
          final calls = <int>[];
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              calls.add(session.connectionId);
              if (session.connectionId == 10) {
                throw StateError('channel closed');
              }
              return [_bridge(pending: 1)];
            },
          );
          final subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            // Failures at 0, 5, 15 and 35 s leave the old connection backing
            // off for seven more intervals.
            ..elapse(connectionAttentionPollInterval * 7);
          expect(calls, [10, 10, 10, 10]);

          sessions.replace([_session(connectionId: 11, hostId: 1)]);
          async.flushMicrotasks();
          expect(
            calls.last,
            11,
            reason: 'The new connection is polled immediately.',
          );
          expect(_read(container).hosts[1]?.connectionId, 11);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('a failure that lands after the host switched connection is '
          'ignored', () {
        fakeAsync((async) {
          final old = _session(connectionId: 10, hostId: 1);
          final sessions = _Sessions([old]);
          final manager = FakeAcpSessionManager();
          final oldList = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
          var calls = 0;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) async {
              calls++;
              if (identical(session, old)) return oldList.future;
              return [_bridge(pending: 1)];
            },
          );
          final subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async.flushMicrotasks();

          sessions.replace([_session(connectionId: 11, hostId: 1)]);
          async.flushMicrotasks();
          expect(_read(container).hosts[1]?.connectionId, 11);

          oldList.completeError(StateError('channel closed'));
          async.flushMicrotasks();
          expect(
            _read(container).hosts[1]?.connectionId,
            11,
            reason: 'The old failure does not drop the new state.',
          );
          async.elapse(connectionAttentionPollInterval);
          expect(calls, 3, reason: 'Nor does it back off the new connection.');

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('a list that finishes after its host disconnects is dropped', () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager();
          final pendingList = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
          var calls = 0;
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (session) {
              calls++;
              return pendingList.future;
            },
          );
          final subscription = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(connectionAttentionPollInterval * 2);
          expect(calls, 1, reason: 'Overlapping polls share one request.');

          sessions.dropAll();
          pendingList.complete([_bridge(pending: 1)]);
          async.flushMicrotasks();
          expect(_read(container).hosts, isEmpty);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });
    });

    testWidgets(
      'resuming during a bridge read refreshes as soon as the stale read finishes',
      (tester) async {
        final manager = FakeAcpSessionManager();
        final old = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
        var calls = 0;
        final container = _container(
          sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
          manager: manager,
          monkeyMux: _StubMonkeyMuxService([
            _nativeWindow('old'),
            _nativeWindow('new'),
          ]),
          lister: (_) async {
            calls++;
            if (calls == 1) return old.future;
            return [_bridge(id: 'new', pending: 1)];
          },
        );
        final subscription = container.listen(waitingOnYouProvider, (_, _) {});
        await tester.pump();
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await tester.pump();
        expect(calls, 1);
        old.complete([_bridge(id: 'old', pending: 1)]);
        await tester.pump(const Duration(milliseconds: 1));
        expect(calls, 2);
        expect(
          (subscription.read().items.single as WaitingOnYouItem).key.bridgeId,
          'new',
        );
        subscription.close();
        container.dispose();
        await manager.dispose();
      },
    );

    testWidgets('polling follows the app lifecycle, not window focus', (
      tester,
    ) async {
      final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
      final manager = FakeAcpSessionManager();
      var calls = 0;
      final container = _container(
        sessions: sessions,
        manager: manager,
        lister: (session) async {
          calls++;
          return [_bridge(pending: 1)];
        },
      );
      final subscription = container.listen(
        connectionBridgeMetadataProvider,
        (_, _) {},
      );
      await tester.pump();
      expect(calls, 1);

      // An unfocused desktop or split-screen window is still on screen.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(connectionAttentionPollInterval);
      expect(calls, 2);

      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(
        _read(container).hosts,
        isEmpty,
        reason: 'Stale counts are dropped.',
      );
      sessions.replace([_session(connectionId: 11, hostId: 1)]);
      await tester.pump(connectionAttentionPollInterval * 3);
      expect(calls, 2);

      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(
        calls,
        3,
        reason: 'Returning to the foreground refreshes at once.',
      );
      expect(_read(container).hosts, contains(1));

      // With nothing watching, returning does not run an unwatched poll.
      subscription.close();
      await tester.pump(const Duration(seconds: 2));
      sessions.replace([_session(connectionId: 12, hostId: 1)]);
      await tester.pump();
      expect(calls, 3);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(calls, 3);

      container.dispose();
      await manager.dispose();
    });

    test('non-leading replacements and resolutions update without a poll', () {
      fakeAsync((async) {
        final now = DateTime(2026);
        AcpSessionState waiting(DateTime time) => fakeAcpSession(
          pendingPermissions: [
            _permission(now),
            _permission(time, key: 'other'),
          ],
        );
        final manager = FakeAcpSessionManager(sessions: [waiting(now)]);
        final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
        var calls = 0;
        final container = _container(
          sessions: sessions,
          manager: manager,
          lister: (_) async {
            calls++;
            return [_bridge(pending: 2)];
          },
        );
        final subscription = container.listen(waitingOnYouProvider, (_, _) {});
        async
          ..flushMicrotasks()
          ..elapse(Duration.zero);
        final original = subscription.read().items;
        expect(original, hasLength(2));
        manager.emit(
          AcpSessionManagerState(sessions: [waiting(DateTime(2027))]),
        );
        async
          ..flushMicrotasks()
          ..elapse(Duration.zero);
        expect(subscription.read().items.first.since, DateTime(2027));
        expect(
          subscription.read().items.first.identity,
          isNot(isIn(original.map((item) => item.identity))),
        );
        manager.emit(AcpSessionManagerState(sessions: [fakeAcpSession()]));
        async.flushMicrotasks();
        expect(subscription.read().items, isEmpty);
        expect(calls, 1);
        subscription.close();
        container.dispose();
        unawaited(manager.dispose());
      });
    });

    test(
      'a disconnected or replaced connection cannot lend stale requests',
      () {
        fakeAsync((async) {
          final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
          final manager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                status: AcpConnectionStatus.detached,
                pendingPermissions: [_permission(DateTime(2026))],
              ),
            ],
          );
          final container = _container(
            sessions: sessions,
            manager: manager,
            lister: (s) async => [
              _bridge(pending: s.connectionId == 10 ? 1 : 0),
            ],
          );
          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);
          expect(subscription.read().items, hasLength(1));
          sessions.dropAll();
          expect(subscription.read().items, isEmpty);
          expect(
            subscription.read().unavailable.single,
            contains('disconnected'),
          );
          sessions.replace([_session(connectionId: 11, hostId: 1)]);
          expect(subscription.read().items, isEmpty);
          expect(
            subscription.read().unavailable.single,
            contains('unverified'),
          );
          async.elapse(connectionAttentionPollInterval);
          expect(subscription.read().items, isEmpty);
          expect(subscription.read().unavailable, isEmpty);
          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      },
    );

    test('reconnecting host requests are unverified and sign-in is never counted twice', () {
      fakeAsync((async) {
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(status: AcpConnectionStatus.reconnecting),
            fakeAcpSession(
              key: fakeAcpKey(hostId: 2),
              status: AcpConnectionStatus.failed,
              error: const AcpSessionError(
                kind: AcpSessionErrorKind.authenticationRequired,
                message: 'Sign in',
              ),
              pendingPermissions: [_permission(DateTime(2026))],
            ),
          ],
        );
        final container = _container(
          sessions: _Sessions([
            _session(connectionId: 10, hostId: 1),
            _session(connectionId: 20, hostId: 2),
          ]),
          manager: manager,
          lister: (session) async {
            if (session.hostId == 2) throw StateError('Unavailable');
            return [_bridge(pending: 1, permissions: 1, inputs: 0)];
          },
        );
        final inbox = container.listen(waitingOnYouProvider, (_, _) {});
        async.flushMicrotasks();
        final signIn = inbox.read().items.single as WaitingOnYouItem;
        expect(signIn.key.hostId, 2);
        expect(signIn.reason, AttentionReason.signIn);
        expect(inbox.read().unavailable, ['Host 1 · requests unverified']);
        inbox.close();
        container.dispose();
        unawaited(manager.dispose());
      });
    });

    test(
      'a plain terminal reports and clears blocked work without SSH probes',
      () {
        fakeAsync((async) {
          final shell = _session(connectionId: 10, hostId: 1, backend: null);
          final manager = FakeAcpSessionManager();
          var calls = 0;
          final container = _container(
            sessions: _Sessions([shell]),
            manager: manager,
            lister: (_) async {
              calls++;
              return [];
            },
          );
          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async.flushMicrotasks();
          shell.debugHandlePrivateOsc('7501', const [
            'state=blocked:kind=question',
          ]);
          async.flushMicrotasks();
          final item = subscription.read().items.single as WaitingTerminal;
          expect(item.reason, AttentionReason.input);
          expect(item.target.connectionId, 10);
          shell.debugHandlePrivateOsc('7501', const ['state=working']);
          async.elapse(connectionAttentionPollInterval);
          expect(subscription.read().items, isEmpty);
          expect(calls, 0);
          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      },
    );

    test('saved fork keys resolve explicit owner references only within their bridge', () {
      fakeAsync((async) {
        AcpRecentSessionRef recent(int host, String bridge, String id) =>
            AcpRecentSessionRef(
              hostId: host,
              providerId: 'builtin:copilot-cli',
              bridgeId: bridge,
              acpSessionId: id,
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026),
            );
        final saved = recent(1, 'bridge-1', 'saved-fork');
        final manager = FakeAcpSessionManager(
          recents: [
            recent(2, 'bridge-1', 'elsewhere'),
            recent(1, 'another', 'elsewhere'),
            saved,
          ],
        );
        var owner = 'elsewhere';
        final container = _container(
          manager: manager,
          sessions: _Sessions([_session(connectionId: 10, hostId: 1)]),
          lister: (_) async => [
            _bridge(
              pending: 1,
              permissions: 1,
              inputs: 0,
              permissionRef: MonkeyMuxAcpBridgeMetadata.sessionRef(owner),
            ),
          ],
        );
        final inbox = container.listen(waitingOnYouProvider, (_, _) {});
        async
          ..flushMicrotasks()
          ..elapse(Duration.zero);
        expect(inbox.read().items, isEmpty);
        expect(inbox.read().unavailable.single, contains('unverified'));
        owner = 'saved-fork';
        async.elapse(connectionAttentionPollInterval);
        final item = inbox.read().items.single as WaitingOnYouItem;
        expect(item.key, saved.key);
        expect(item.tracked, isFalse);
        expect(Uri.parse(item.chatLocation).queryParameters['s'], 'saved-fork');
        expect(inbox.read().unavailable, isEmpty);
        inbox.close();
        container.dispose();
        unawaited(manager.dispose());
      });
    });

    test('waitingOnYouProvider surfaces a request within one poll', () {
      fakeAsync((async) {
        final sessions = _Sessions([_session(connectionId: 10, hostId: 1)]);
        final manager = FakeAcpSessionManager();
        var pending = 0;
        final container = _container(
          sessions: sessions,
          manager: manager,
          lister: (session) async => [_bridge(pending: pending)],
        );
        final subscription = container.listen(waitingOnYouProvider, (_, _) {});
        async.flushMicrotasks();
        expect(container.read(waitingOnYouProvider).items, isEmpty);

        pending = 1;
        async.elapse(connectionAttentionPollInterval);
        final items = container.read(waitingOnYouProvider).items;
        expect(items, hasLength(1));
        expect(
          (items.single as WaitingOnYouItem).key,
          AcpSessionKey.of(
            hostId: 1,
            providerId: 'builtin:copilot-cli',
            bridgeId: 'bridge-1',
            acpSessionId: 'session-1',
          ),
        );

        subscription.close();
        container.dispose();
        unawaited(manager.dispose());
      });
    });

    test('background status counts live work once, without polling', () async {
      final first = _session(connectionId: 10, hostId: 1);
      final sessions = _Sessions([
        first,
        _session(connectionId: 11, hostId: 1),
      ]);
      final mux = _MockMonkeyMuxService();
      final windows = StreamController<TmuxWindowChangeEvent>();
      when(() => mux.watchWindowStatusChanges(first, 'main'))
          .thenAnswer((_) => windows.stream);
      final busy = fakeAcpSession(promptStatus: AcpPromptStatus.streaming);
      final manager = FakeAcpSessionManager(
        sessions: [
          busy.copyWith(pendingPermissions: [_permission(DateTime(2026))]),
          fakeAcpSession(
            key: fakeAcpKey(hostId: 2),
            promptStatus: AcpPromptStatus.streaming,
          ),
        ],
      );
      final container = _container(
        sessions: sessions,
        manager: manager,
        monkeyMux: mux,
        lister: (_) => fail('must not poll'),
      );
      addTearDown(manager.dispose);
      addTearDown(windows.close);
      addTearDown(container.dispose);
      final counts = container.listen(backgroundWorkCountsProvider, (_, _) {});
      windows.add(
        TmuxWindowListEvent([
          _nativeWindow('bridge-1'),
          const TmuxWindow(
            index: 0,
            name: 'shell',
            isActive: true,
            programStatus: TerminalProgramStatus(
              state: TerminalProgramState.working,
            ),
          ),
          const TmuxWindow(
            index: 1,
            name: 'shell',
            isActive: false,
            programStatus: TerminalProgramStatus(
              state: TerminalProgramState.blocked,
            ),
          ),
        ]),
      );
      await pumpEventQueue();
      expect(counts.read(), (working: 1, waiting: 2));
      windows.add(const TmuxWindowReloadEvent());
      manager.emit(AcpSessionManagerState(sessions: [busy]));
      await pumpEventQueue();
      expect(counts.read(), (working: 1, waiting: 0));
      sessions.dropAll();
      await pumpEventQueue();
      expect(counts.read(), (working: 0, waiting: 0));
      expect(windows.hasListener, isFalse);
    });

    group('workspace bridge scoping', () {
      Stream<TmuxWindowChangeEvent> openWindowList(List<TmuxWindow> list) =>
          Stream<TmuxWindowChangeEvent>.multi((controller) {
            controller.add(TmuxWindowListEvent(list));
          });

      test('connected host does not claim waiting bridges from a disconnected sibling host on the same machine', () {
        fakeAsync((async) {
          final keyboardSession = _session(
            connectionId: 9,
            hostId: 17,
            workspace: 'keyboard',
          );
          final monkeyMux = _MockMonkeyMuxService();
          when(
            () =>
                monkeyMux.watchWindowStatusChanges(keyboardSession, 'keyboard'),
          ).thenAnswer(
            (_) => openWindowList([
              const TmuxWindow(index: 0, id: '@0', name: 'zsh', isActive: true),
              _nativeWindow('bridge-keyboard'),
            ]),
          );
          final disconnectedSession = fakeAcpSession(
            key: fakeAcpKey(
              hostId: 16,
              providerId: 'builtin:codex',
              bridgeId: 'bridge-monkeyssh',
              acpSessionId: 'codex-1',
            ),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final manager = FakeAcpSessionManager(
            sessions: [disconnectedSession],
          );
          final container = _container(
            sessions: _Sessions([keyboardSession]),
            manager: manager,
            monkeyMux: monkeyMux,
            lister: (_) async => [
              _bridge(id: 'bridge-keyboard'),
              _bridge(
                id: 'bridge-monkeyssh',
                providerId: 'builtin:codex',
                provider: 'Codex',
                sessionId: 'codex-1',
                sessionTitle: 'Share sheet integration',
                pending: 1,
                permissions: 0,
                inputs: 1,
              ),
            ],
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          final snapshot = subscription.read();
          expect(snapshot.items, isEmpty);
          expect(snapshot.unavailable, ['Host 16 · disconnected']);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('two connected hosts on the same machine only list each bridge under its owning host', () {
        fakeAsync((async) {
          final monkeysshSession = _session(
            connectionId: 10,
            hostId: 16,
            workspace: 'monkeyssh',
          );
          final keyboardSession = _session(
            connectionId: 9,
            hostId: 17,
            workspace: 'keyboard',
          );
          final monkeyMux = _MockMonkeyMuxService();
          when(
            () => monkeyMux.watchWindowStatusChanges(
              monkeysshSession,
              'monkeyssh',
            ),
          ).thenAnswer(
            (_) => openWindowList([
              const TmuxWindow(
                index: 1,
                id: '@1',
                name: 'codex',
                isActive: false,
                nativeAcpBridgeId: 'bridge-monkeyssh',
                nativeAcpProviderId: 'builtin:codex',
              ),
            ]),
          );
          when(
            () =>
                monkeyMux.watchWindowStatusChanges(keyboardSession, 'keyboard'),
          ).thenAnswer(
            (_) => openWindowList([_nativeWindow('bridge-keyboard')]),
          );
          final manager = FakeAcpSessionManager();
          final sharedBridges = [
            _bridge(id: 'bridge-keyboard'),
            _bridge(
              id: 'bridge-monkeyssh',
              providerId: 'builtin:codex',
              provider: 'Codex',
              sessionId: 'codex-1',
              pending: 1,
              permissions: 0,
              inputs: 1,
            ),
          ];
          final container = _container(
            sessions: _Sessions([monkeysshSession, keyboardSession]),
            manager: manager,
            monkeyMux: monkeyMux,
            lister: (_) async => sharedBridges,
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          final item = subscription.read().items.single as WaitingOnYouItem;
          expect(item.key.hostId, 16);
          expect(item.key.bridgeId, 'bridge-monkeyssh');

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('bridges hosted in a second workspace on the same host stay visible until that workspace disconnects', () {
        fakeAsync((async) {
          final primary = _session(
            connectionId: 10,
            hostId: 1,
            workspace: 'main',
          );
          final secondary = _session(
            connectionId: 11,
            hostId: 1,
            workspace: 'side',
          );
          final monkeyMux = _MockMonkeyMuxService();
          when(() => monkeyMux.watchWindowStatusChanges(primary, 'main'))
              .thenAnswer((_) => openWindowList(const []));
          when(() => monkeyMux.watchWindowStatusChanges(secondary, 'side'))
              .thenAnswer(
                (_) => openWindowList([
                  const TmuxWindow(
                    index: 1,
                    id: '@2',
                    name: 'agent',
                    isActive: false,
                    nativeAcpBridgeId: 'bridge-current',
                    nativeAcpPreviousBridgeIds: ['bridge-replaced'],
                    nativeAcpProviderId: 'builtin:copilot-cli',
                  ),
                ]),
              );
          final sessions = _Sessions([primary, secondary]);
          final manager = FakeAcpSessionManager();
          final container = _container(
            sessions: sessions,
            manager: manager,
            monkeyMux: monkeyMux,
            lister: (_) async => [_bridge(id: 'bridge-replaced', pending: 1)],
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          expect(subscription.read().items, hasLength(1));
          expect(
            (subscription.read().items.single as WaitingOnYouItem).key.bridgeId,
            'bridge-replaced',
          );

          sessions.replace([primary]);
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);
          expect(subscription.read().items, isEmpty);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('unconfirmed workspace withholds host-reported bridges and marks retained decisions unverified until confirmed', () {
        fakeAsync((async) {
          final session = _session(
            connectionId: 10,
            hostId: 1,
            workspace: 'main',
          );
          final changes = StreamController<TmuxWindowChangeEvent>.broadcast();
          final monkeyMux = _MockMonkeyMuxService();
          when(() => monkeyMux.watchWindowStatusChanges(session, 'main'))
              .thenAnswer((_) => changes.stream);
          final detached = fakeAcpSession(
            key: fakeAcpKey(),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final manager = FakeAcpSessionManager(sessions: [detached]);
          final container = _container(
            sessions: _Sessions([session]),
            manager: manager,
            monkeyMux: monkeyMux,
            lister: (_) async => [
              _bridge(pending: 1),
              _bridge(id: 'bridge-other-workspace', pending: 1),
            ],
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          expect(subscription.read().items, isEmpty);
          expect(subscription.read().unavailable, [
            'Host 1 · requests unverified',
          ]);

          changes.add(TmuxWindowListEvent([_nativeWindow('bridge-1')]));
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          expect(subscription.read().unavailable, isEmpty);
          final item = subscription.read().items.single as WaitingOnYouItem;
          expect(item.key.bridgeId, 'bridge-1');

          // Dropping the workspace control channel invalidates confirmation
          // without treating the workspace as confirmed empty.
          changes.add(const TmuxWindowReloadEvent());
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          expect(subscription.read().items, isEmpty);
          expect(subscription.read().unavailable, [
            'Host 1 · requests unverified',
          ]);

          changes.add(TmuxWindowListEvent([_nativeWindow('bridge-1')]));
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          expect(subscription.read().unavailable, isEmpty);
          expect(
            (subscription.read().items.single as WaitingOnYouItem).key.bridgeId,
            'bridge-1',
          );

          subscription.close();
          unawaited(changes.close());
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('plain SSH host only claims bridges tracked on that host', () {
        fakeAsync((async) {
          final plain = _session(connectionId: 10, hostId: 1, backend: null);
          final tracked = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'bridge-mine'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final manager = FakeAcpSessionManager(sessions: [tracked]);
          final container = _container(
            sessions: _Sessions([plain]),
            manager: manager,
            lister: (_) async => [
              _bridge(id: 'bridge-mine', pending: 1),
              _bridge(id: 'bridge-other-host', pending: 1),
            ],
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          final item = subscription.read().items.single as WaitingOnYouItem;
          expect(item.key.bridgeId, 'bridge-mine');

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });

      test('unnamed MonkeyMux attachment stays unconfirmed without bypassing workspace scoping', () {
        fakeAsync((async) {
          final named = _session(
            connectionId: 10,
            hostId: 1,
            workspace: 'main',
          );
          final unnamed = _session(
            connectionId: 11,
            hostId: 1,
            unnamedWorkspace: true,
          );
          final monkeyMux = _MockMonkeyMuxService();
          when(() => monkeyMux.watchWindowStatusChanges(named, 'main'))
              .thenAnswer((_) => openWindowList([_nativeWindow('bridge-own')]));
          final retainedUnverified = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'bridge-pending'),
            status: AcpConnectionStatus.detached,
            pendingPermissions: [_permission(DateTime(2026))],
          );
          final manager = FakeAcpSessionManager(sessions: [retainedUnverified]);
          final container = _container(
            sessions: _Sessions([named, unnamed]),
            manager: manager,
            monkeyMux: monkeyMux,
            lister: (_) async => [
              _bridge(id: 'bridge-own', pending: 1),
              _bridge(id: 'bridge-other-host', pending: 1),
            ],
          );

          final subscription = container.listen(
            waitingOnYouProvider,
            (_, _) {},
          );
          async
            ..flushMicrotasks()
            ..elapse(Duration.zero);

          final snapshot = subscription.read();
          expect(
            snapshot.items.cast<WaitingOnYouItem>().map(
              (item) => item.key.bridgeId,
            ),
            ['bridge-own'],
          );
          expect(snapshot.unavailable, ['Host 1 · requests unverified']);

          subscription.close();
          container.dispose();
          unawaited(manager.dispose());
        });
      });
    });
  });
}
