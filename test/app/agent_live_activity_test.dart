import 'dart:async';

import 'package:clock/clock.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/agent_live_activity.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/connection_attention.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/background_ssh_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';

import '../helpers/mocks.dart' show MockMonkeyMuxService;
import '../support/fake_acp_session_manager.dart';

class _Client extends Mock implements SSHClient {}

// The underlying switches stay enabled while delivery is silenced.
class _MutedPrefs extends HostNotificationPrefs {
  const _MutedPrefs(this.until);

  final DateTime until;

  @override
  bool allows(HostNotificationKind kind, {DateTime? now}) =>
      !(now ?? clock.now()).isBefore(until) && super.allows(kind);

  // The preferences stream is distinct. A deadline-only edit must be a
  // new value even though every underlying switch is still enabled.
  @override
  bool operator ==(Object other) =>
      other is _MutedPrefs && other.until == until && super == other;

  @override
  int get hashCode => Object.hash(super.hashCode, until);
}

AcpAwaitingElicitation _browser(String id) => AcpAwaitingElicitation(
  elicitationId: id,
  url: 'https://example.test/private-step',
  acceptedAt: clock.now(),
);

AcpSessionState _heldElsewhere(AcpSessionState session) => session.copyWith(
  attached: false,
  transportState: MonkeyMuxAcpTransportState(
    status: MonkeyMuxAcpTransportStatus.heldElsewhere,
    bridgeId: 'bridge-1',
    lastDeliveredSequence: 0,
    writer: MonkeyMuxAcpRemoteWriter(
      lastActiveAt: DateTime(2026),
      leaseLost: true,
    ),
  ),
);

class _Auth extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unknown;

  AuthState get current => state;

  set current(AuthState value) => state = value;
}

class _Enabled extends BooleanSettingsNotifier {
  _Enabled() : super(SettingKeys.agentLiveActivity, defaultValue: false);

  @override
  bool build() => false;

  bool get current => state;

  set current(bool value) => state = value;
}

class _Timeout extends AutoLockTimeoutNotifier {
  @override
  int build() => 1;
}

class _Connections extends ActiveSessionsNotifier {
  final session = SshSession(
    connectionId: 42,
    hostId: 1,
    client: _Client(),
    config: const SshConnectionConfig(
      hostname: 'secret.test',
      port: 22,
      username: 'private',
    ),
  );

  @override
  Map<int, SshConnectionState> build() => {42: SshConnectionState.connected};

  final _additional = <int, SshSession>{};

  @override
  SshSession? getSession(int connectionId) =>
      connectionId == session.connectionId
      ? session
      : _additional[connectionId];

  void attach(SshSession other) {
    _additional[other.connectionId] = other;
    state = {...state, other.connectionId: SshConnectionState.connected};
  }

  void dropConnection() => state = {};
}

AcpPendingPermission _permission(String id, {String sessionId = 'private'}) =>
    AcpPendingPermission(
      requestKey: id,
      sessionId: sessionId,
      toolCallId: 'call',
      options: const [],
      requestedAt: clock.now(),
    );

MonkeyMuxAcpBridgeMetadata _bridge(
  String id, {
  int pending = 0,
  int turns = 0,
  int clients = 0,
  String? primary = 'session-1',
  int? decisions,
  String? owner,
  bool question = false,
  String? additionalQuestion,
  Set<String>? busy,
}) => MonkeyMuxAcpBridgeMetadata(
  id: id,
  provider: 'private',
  providerId: 'custom',
  sessionId: primary,
  commandHash: 'private',
  state: MonkeyMuxAcpProviderState.running,
  clientCount: clients,
  pendingPermissionCount: question ? 0 : decisions,
  permissionSessionRef: question ? null : pushNativeChat(id, owner)?.sessionRef,
  pendingInputCount: question || decisions == null
      ? decisions
      : additionalQuestion == null
      ? 0
      : 1,
  inputSessionRef: pushNativeChat(
    id,
    question ? owner : additionalQuestion,
  )?.sessionRef,
  inFlightSessionRefs: busy
      ?.map((s) => pushNativeChat(id, s)!.sessionRef)
      .toSet(),
  pendingRequestCount: pending,
  inFlightTurnCount: turns,
  lastActivity: DateTime(2026),
  startedAt: DateTime(2026),
  nextSequence: 1,
);

AgentActivitySummary _summary({
  List<AcpSessionState> sessions = const [],
  List<MonkeyMuxAcpBridgeMetadata> bridges = const [],
  List<TmuxWindow> windows = const [],
  HostNotificationPrefs prefs = const HostNotificationPrefs(),
}) => summarizeAgentActivity(
  sessions: sessions,
  bridges: HostBridgeMetadata({
    1: HostBridges(connectionId: 42, bridges: bridges),
  }),
  connectedHosts: {1: prefs},
  workspaces: [
    for (final connectionId in [42, 43])
      (
        hostId: 1,
        connectionId: connectionId,
        name: 'private',
        windows: windows,
      ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final working = fakeAcpSession(
    promptStatus: AcpPromptStatus.streaming,
    lastActivityAt: clock.now(),
  );
  final waiting = working.copyWith(
    title: 'sensitive prompt',
    pendingPermissions: [_permission('first'), _permission('second')],
  );

  test('counts decisions once, prefers the waiting chat and ignores disconnected hosts', () {
    final summary = _summary(
      sessions: [
        waiting,
        working.copyWith(key: fakeAcpKey(hostId: 2)),
        working.copyWith(key: fakeAcpKey(bridgeId: 'other')),
        fakeAcpSession(key: fakeAcpKey(bridgeId: 'idle')),
      ],
      bridges: [_bridge('bridge-1', pending: 2, turns: 1)],
      windows: const [
        TmuxWindow(
          index: 3,
          id: '@5',
          name: 'private',
          isActive: false,
          nativeAcpBridgeId: 'bridge-1',
          nativeAcpProviderId: 'builtin:copilot-cli',
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.working,
          ),
        ),
      ],
    );
    expect(summary.requests, 2);
    expect(summary.running, 1);
    final uri = Uri.parse(summary.location!);
    expect(uri.path, '/terminal/1');
    expect(uri.queryParameters, containsPair('connectionId', '42'));
    expect(uri.queryParameters, containsPair('tmuxWindowId', '@5'));
    expect(uri.queryParameters, containsPair('s', 'session-1'));
  });

  test(
    'retained requests need a current bridge, idle live state overrides a poll',
    () {
      final detached = waiting.copyWith(status: AcpConnectionStatus.detached);
      expect(_summary(sessions: [detached]).requests, 0);
      expect(
        _summary(
          sessions: [detached],
          bridges: [_bridge('bridge-1', pending: 1)],
        ).requests,
        1,
      );
      expect(
        _summary(
          sessions: [fakeAcpSession()],
          bridges: [_bridge('bridge-1', turns: 1)],
        ).running,
        0,
      );
      final summary = _summary(
        bridges: [_bridge('a', pending: 1), _bridge('b', turns: 1)],
      );
      expect(summary.requests, 1);
      expect(summary.running, 1);
      expect(
        _summary(
          sessions: [working],
          bridges: [_bridge('b', turns: 1)],
        ).location,
        isNull,
      );
    },
  );

  test(
    'browser steps count once alongside permissions and bridge decisions',
    () {
      final browser = working.copyWith(awaitingElicitations: [_browser('one')]);
      final two = _summary(
        sessions: [
          browser.copyWith(
            awaitingElicitations: [_browser('one'), _browser('two')],
          ),
        ],
      );
      expect(two.requests, 2);
      expect(two.running, 0);
      expect(Uri.parse(two.location!).queryParameters['s'], 'session-1');

      final mixed = _summary(
        sessions: [
          browser.copyWith(pendingPermissions: [_permission('p')]),
        ],
        bridges: [_bridge('bridge-1', pending: 1, decisions: 1, clients: 1)],
      );
      expect(mixed.requests, 2);
      expect(mixed.running, 0);
      expect(mixed.location, two.location);
      // Accepted URL steps are no longer pending RPCs. A sibling's
      // outstanding permission must not be subtracted as a duplicate.
      final sibling = _summary(
        sessions: [browser],
        bridges: [
          _bridge(
            'bridge-1',
            primary: 'other',
            pending: 1,
            decisions: 1,
            clients: 1,
          ),
        ],
      );
      expect(sibling.requests, 2);
      expect(sibling.location, isNull);
    },
  );

  test('browser consent overlap and mirrored forks represent one decision', () {
    final pending = AcpSessionElicitation(
      requestKey: 'url-question',
      requestedAt: clock.now(),
      request: const AcpUrlElicitation(
        message: 'private',
        scope: AcpElicitationScope.request(1),
        elicitationId: 'shared',
        url: 'https://example.test/private-step',
      ),
    );
    final accepting = working.copyWith(
      pendingElicitations: [pending],
      awaitingElicitations: [_browser('shared')],
    );
    final other = accepting.copyWith(key: fakeAcpKey(acpSessionId: 'other'));
    final blocked = accepting.copyWith(
      pendingElicitations: [],
      childStates: {
        'child': (
          status: 'requires_action',
          title: 'private',
          description: null,
          canCancel: false,
          stopping: false,
        ),
      },
    );
    final mirror = other.copyWith(pendingElicitations: []);
    for (final sessions in [
      [blocked, mirror],
      [mirror, blocked],
    ]) {
      expect(_summary(sessions: sessions), (
        running: 0,
        requests: 1,
        location: null,
      ));
    }
    for (final sessions in [
      [accepting],
      [accepting, other],
      [other.copyWith(pendingElicitations: []), accepting],
    ]) {
      final summary = _summary(sessions: sessions);
      expect(summary.requests, 1);
      expect(summary.running, 0);
    }
    expect(
      _summary(
        sessions: [
          accepting,
          accepting.copyWith(key: fakeAcpKey(bridgeId: 'other')),
        ],
      ).requests,
      2,
    );
  });

  test(
    'browser steps obey ownership, live status and effective mute policy',
    () {
      final browser = working.copyWith(awaitingElicitations: [_browser('one')]);
      final held = _heldElsewhere(browser);
      expect(held.remoteWriter, isNotNull);
      expect(
        _summary(sessions: [held], bridges: [_bridge('bridge-1', pending: 1)]),
        (running: 0, requests: 0, location: null),
      );
      for (final status in [
        AcpConnectionStatus.detached,
        AcpConnectionStatus.reconnecting,
        AcpConnectionStatus.closed,
      ]) {
        expect(_summary(sessions: [browser.copyWith(status: status)]), (
          running: 0,
          requests: 0,
          location: null,
        ));
      }
      expect(
        _summary(
          sessions: [browser],
          prefs: const HostNotificationPrefs(agentAttention: false),
        ),
        (running: 0, requests: 0, location: null),
      );
      final prefs = _MutedPrefs(clock.now().add(const Duration(minutes: 1)));
      expect(
        _summary(
          sessions: [
            browser,
            working.copyWith(key: fakeAcpKey(bridgeId: 'other')),
          ],
          prefs: prefs,
        ),
        (running: 0, requests: 0, location: null),
      );
    },
  );

  test(
    'a blocked untracked fork is anonymous even if setup names a local chat',
    () {
      final summary = _summary(
        sessions: [fakeAcpSession()],
        bridges: [
          _bridge(
            'bridge-1',
            clients: 1,
            pending: 1,
            decisions: 1,
            turns: 1,
            busy: {'untracked'},
          ),
        ],
      );
      expect(summary, (running: 0, requests: 1, location: null));
    },
  );

  test(
    'a blocked child asks for attention once, including with a decision card',
    () {
      final blocked = working.copyWith(
        childStates: {
          'child': (
            status: 'requires_action',
            title: 'private',
            description: null,
            canCancel: false,
            stopping: false,
          ),
        },
      );
      for (final session in [
        blocked,
        blocked.copyWith(pendingPermissions: [_permission('request')]),
      ]) {
        final summary = _summary(sessions: [session]);
        expect(summary.running, 0);
        expect(summary.requests, 1);
      }
    },
  );

  test('only host evidence matching a quiet card can renew it', () {
    final old = DateTime(2025);
    final card = AcpPendingPermission(
      requestKey: 'p',
      sessionId: 'session-1',
      toolCallId: 't',
      options: const [],
      requestedAt: old,
    );
    for (final owner in [null, 'sibling', 'session-1']) {
      final host = HostBridges(
        connectionId: 42,
        bridges: [
          _bridge(
            'bridge-1',
            clients: 1,
            pending: 1,
            decisions: 1,
            owner: owner,
          ),
        ],
      );
      final observations = <DateTime>[];
      final summary = summarizeAgentActivity(
        sessions: [
          working.copyWith(pendingPermissions: [card]),
        ],
        bridges: HostBridgeMetadata({1: host}),
        connectedHosts: const {1: HostNotificationPrefs()},
        workspaces: const [],
        onObservation: observations.add,
      );
      // A sibling's confirmed request contributes a separate observation.
      // It cannot replace the older local observation in the aggregate.
      expect(observations, [
        if (owner == 'session-1') host.observedAt else old,
        if (owner == 'sibling') host.observedAt,
      ]);
      expect(summary.requests, owner == 'sibling' ? 2 : 1);
      if (owner == 'sibling') expect(summary.location, isNull);
    }
  });

  for (final question in [true, false]) {
    test(
      'a child decision counts once, renews and opens the parent (question: $question)',
      () {
        final old = DateTime(2025);
        final session = working.copyWith(
          pendingPermissions: [
            if (!question)
              AcpPendingPermission(
                requestKey: 'p',
                sessionId: 'child',
                toolCallId: 't',
                options: const [],
                requestedAt: old,
              ),
          ],
          pendingElicitations: [
            if (question)
              AcpSessionElicitation(
                requestKey: 'q',
                requestedAt: old,
                request: const AcpUrlElicitation(
                  scope: AcpElicitationScope.session('child'),
                  message: 'private',
                  elicitationId: 'step',
                  url: 'https://example.test',
                ),
              ),
          ],
        );
        final host = HostBridges(
          connectionId: 42,
          bridges: [
            _bridge(
              'bridge-1',
              clients: 1,
              pending: 1,
              decisions: 1,
              owner: 'child',
              question: question,
              turns: 1,
              busy: {'child'},
            ),
          ],
        );
        final times = <DateTime>[];
        final summary = summarizeAgentActivity(
          sessions: [session],
          bridges: HostBridgeMetadata({1: host}),
          connectedHosts: const {1: HostNotificationPrefs()},
          workspaces: const [],
          onObservation: times.add,
        );
        expect(times, [host.observedAt]);
        expect(summary.requests, 1);
        expect(summary.running, 0);
        expect(Uri.parse(summary.location!).queryParameters['s'], 'session-1');
      },
    );
  }

  test('a parent reference confirms only a known child decision', () {
    final old = DateTime(2025);
    final session = working.copyWith(
      pendingPermissions: [
        AcpPendingPermission(
          requestKey: 'p',
          sessionId: 'child',
          toolCallId: 't',
          options: const [],
          requestedAt: old,
        ),
      ],
    );
    final host = HostBridges(
      connectionId: 42,
      bridges: [
        _bridge(
          'bridge-1',
          pending: 1,
          decisions: 1,
          clients: 1,
          owner: 'session-1',
        ),
      ],
    );
    for (final knownChild in [true, false]) {
      final dates = <DateTime>[];
      final summary = summarizeAgentActivity(
        sessions: [
          session.copyWith(
            childStates: {
              if (knownChild)
                'child': (
                  status: 'requires_action',
                  title: null,
                  description: null,
                  canCancel: false,
                  stopping: false,
                ),
            },
          ),
        ],
        bridges: HostBridgeMetadata({1: host}),
        connectedHosts: const {1: HostNotificationPrefs()},
        workspaces: const [],
        onObservation: dates.add,
      );
      expect(dates.single, knownChild ? host.observedAt : old);
      expect(summary.requests, 1);
    }
  });

  test('a sibling work report cannot renew an old blocked child', () {
    final old = DateTime(2025);
    final times = <DateTime>[];
    summarizeAgentActivity(
      sessions: [
        working.copyWith(
          workObservedAt: clock.now(),
          childStates: {
            'child': (
              status: 'requires_action',
              title: 'private',
              description: null,
              canCancel: false,
              stopping: false,
            ),
          },
          blockedChildReports: {'child': old},
        ),
      ],
      bridges: HostBridgeMetadata.empty,
      connectedHosts: const {1: HostNotificationPrefs()},
      workspaces: const [],
      onObservation: times.add,
    );
    expect(times, [old]);
  });

  group('child decisions during a host read', () {
    final parent = fakeAcpSession(key: fakeAcpKey(providerId: 'custom'));
    AcpSessionState withCard({required bool question}) => parent.copyWith(
      pendingPermissions: [
        if (!question) _permission('child-permission', sessionId: 'child'),
      ],
      pendingElicitations: [
        if (question)
          AcpSessionElicitation(
            requestKey: 'child-question',
            requestedAt: clock.now(),
            request: AcpFormElicitation(
              scope: const AcpElicitationScope.session('child'),
              message: 'Choose',
              schema: AcpElicitationSchema(fields: const []),
            ),
          ),
      ],
    );

    final childRef = MonkeyMuxAcpBridgeMetadata.sessionRef('child');
    AgentActivitySummary answered({
      required List<AcpSessionState> sessions,
      int count = 1,
      bool question = false,
      String primary = 'session-1',
      MonkeyMuxAcpBridgeMetadata? bridge,
    }) => summarizeAgentActivity(
      sessions: sessions,
      bridges: HostBridgeMetadata({
        1: HostBridges(
          connectionId: 42,
          childDecisions: [(parent.key, AttentionReason.permission, childRef)],
          bridges: [
            bridge ??
                _bridge(
                  'bridge-1',
                  clients: sessions.any((s) => s.isLive) ? 1 : 0,
                  pending: count,
                  decisions: count,
                  owner: 'child',
                  primary: primary,
                  question: question,
                ),
          ],
        ),
      }),
      connectedHosts: const {1: HostNotificationPrefs()},
      workspaces: const [],
    );

    test(
      'retire only the oldest answered slot and keep the other decision',
      () {
        final other = parent.copyWith(
          pendingPermissions: [_permission('other', sessionId: 'session-1')],
        );
        final report = answered(sessions: [other], count: 2);
        expect(report.requests, 1);
        expect(Uri.parse(report.location!).queryParameters['s'], 'session-1');
        // Without a second local card, that remaining slot is unowned.
        expect(answered(sessions: [parent], count: 2), (
          running: 0,
          requests: 1,
          location: null,
        ));
        // The same child may still have a question after permission was given.
        expect(answered(sessions: [parent], question: true), (
          running: 0,
          requests: 1,
          location: null,
        ));
      },
    );

    test('an answer leaves the same child’s question and a busy sibling', () {
      final report = answered(
        sessions: [withCard(question: true)],
        bridge: _bridge(
          'bridge-1',
          clients: 1,
          pending: 2,
          decisions: 1,
          owner: 'child',
          additionalQuestion: 'child',
          turns: 1,
          busy: {'other'},
        ),
      );
      expect(report.requests, 1);
      expect(report.running, 1);
      expect(Uri.parse(report.location!).queryParameters['s'], 'session-1');
    });

    test('a tracked or setup session with the same ID outranks a child', () {
      final direct = fakeAcpSession(
        key: fakeAcpKey(providerId: 'custom', acpSessionId: 'child'),
        status: AcpConnectionStatus.detached,
      );
      for (final report in [
        answered(sessions: [parent, direct]),
        answered(sessions: [direct, parent]),
        answered(sessions: [parent], primary: 'child'),
      ]) {
        expect(report.requests, 1);
        expect(Uri.parse(report.location!).queryParameters['s'], 'child');
      }
    });

    test(
      'a read does not retire a decision after the parent detaches or changes',
      () {
        for (final session in [
          parent.copyWith(status: AcpConnectionStatus.detached),
          parent.copyWith(
            key: fakeAcpKey(providerId: 'custom', acpSessionId: 'replacement'),
          ),
          parent.copyWith(key: fakeAcpKey(providerId: 'different')),
        ]) {
          expect(answered(sessions: [session]), (
            running: 0,
            requests: 1,
            location: null,
          ));
        }
      },
    );

    for (final question in [false, true]) {
      for (final sibling in [false, true]) {
        test('a local answer clears just this poll '
            '(question: $question, running sibling: $sibling)', () {
          fakeAsync((time) {
            final auth = _Auth();
            final enabled = _Enabled();
            final manager = FakeAcpSessionManager(
              sessions: [withCard(question: question)],
            );
            final first = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
            final response = [
              _bridge(
                'bridge-1',
                clients: 1,
                pending: 1,
                decisions: 1,
                owner: 'child',
                question: question,
                turns: sibling ? 1 : 0,
                busy: {if (sibling) 'other'},
              ),
            ];
            var calls = 0;
            final container =
                ProviderContainer(
                    overrides: [
                      authStateProvider.overrideWith(() => auth),
                      agentLiveActivityEnabledProvider.overrideWith(
                        () => enabled,
                      ),
                      liveActivitiesAvailableProvider.overrideWith(
                        (_) async => true,
                      ),
                      activeSessionsProvider.overrideWith(_Connections.new),
                      acpSessionManagerProvider.overrideWithValue(manager),
                      hostNotificationPrefsProvider(1).overrideWith(
                        (_) => Stream.value(const HostNotificationPrefs()),
                      ),
                      connectionBridgeListerProvider.overrideWithValue(
                        (_) async => ++calls == 1 ? first.future : response,
                      ),
                    ],
                  )
                  ..read(authStateProvider)
                  ..read(agentLiveActivityEnabledProvider);
            auth.current = AuthState.notConfigured;
            enabled.current = true;
            final activity = container.listen(
              agentActivityReportProvider,
              (_, _) {},
            );
            time.elapse(Duration.zero);
            expect(calls, 1);
            final original = activity.read();
            expect(original.summary.requests, 1);
            expect(original.tapId, isNotNull);
            manager.emit(AcpSessionManagerState(sessions: [parent]));
            time.elapse(Duration.zero);
            first.complete(response);
            time.elapse(Duration.zero);
            expect(activity.read().summary, (
              running: sibling ? 1 : 0,
              requests: 0,
              location: null,
            ));
            expect(activity.read().resolve(original.tapId), isNull);
            expect(calls, 1);
            // Identical metadata on the next read is new evidence.
            time.elapse(const Duration(seconds: 30));
            expect(calls, 2);
            expect(activity.read().summary, (
              running: sibling ? 1 : 0,
              requests: 1,
              location: null,
            ));
            container.dispose();
            unawaited(manager.dispose());
          });
        });
      }
    }
  });

  test('an answered local card does not migrate to a busy sibling', () {
    final summary = _summary(
      sessions: [fakeAcpSession()],
      bridges: [
        _bridge(
          'bridge-1',
          clients: 1,
          pending: 1,
          decisions: 1,
          owner: 'session-1',
          turns: 1,
          busy: {'other'},
        ),
      ],
    );
    expect(summary, (running: 1, requests: 0, location: null));
  });

  test('multiple detached decisions cannot target the setup fork', () {
    for (final bridge in [
      _bridge('bridge-1', primary: 'a', pending: 2, decisions: 2, owner: 'b'),
      // Even a match only identifies the oldest decision of that kind.
      _bridge(
        'bridge-1',
        primary: 'a',
        pending: 2,
        decisions: 2,
        owner: 'a',
        question: true,
      ),
      _bridge('bridge-1', primary: 'a', pending: 2),
    ]) {
      expect(_summary(bridges: [bridge]), (
        running: 0,
        requests: 2,
        location: null,
      ));
    }
  });

  test('untracked decision owners count without a busy reference', () {
    for (final question in [false, true]) {
      final summary = _summary(
        sessions: [fakeAcpSession()],
        bridges: [
          _bridge(
            'bridge-1',
            clients: 1,
            pending: 2,
            decisions: 2,
            question: question,
            owner: 'untracked',
          ),
        ],
      );
      expect(summary, (running: 0, requests: 2, location: null));
    }
  });

  test('local cards cannot mask a confirmed remote permission', () {
    // The local client may already have received different decisions since
    // the last bridge poll. At least the named sibling request is distinct.
    final summary = _summary(
      sessions: [waiting],
      bridges: [
        _bridge(
          'bridge-1',
          clients: 1,
          pending: 2,
          decisions: 2,
          owner: 'untracked',
        ),
      ],
    );
    expect(summary, (running: 0, requests: 3, location: null));
  });

  test('a confirmed waiting fork leaves another busy fork running', () {
    final summary = _summary(
      sessions: [fakeAcpSession()],
      bridges: [
        _bridge(
          'bridge-1',
          clients: 1,
          pending: 1,
          decisions: 1,
          primary: 'b',
          owner: 'b',
          turns: 2,
          busy: {'b', 'c'},
        ),
      ],
    );
    expect(summary.requests, 1);
    expect(summary.running, 1);
    expect(Uri.parse(summary.location!).queryParameters['s'], 'b');
  });

  test('a detached setup fork keeps running when its sibling waits', () {
    final a = fakeAcpSession(
      key: fakeAcpKey(acpSessionId: 'a'),
      status: AcpConnectionStatus.detached,
    );
    final b = a.copyWith(key: fakeAcpKey(acpSessionId: 'b'));
    for (final primary in ['a', 'b', null]) {
      final report = _summary(
        sessions: [a, b],
        bridges: [
          _bridge(
            'bridge-1',
            primary: primary,
            pending: 1,
            decisions: 1,
            owner: 'b',
            turns: 2,
            busy: {'a', 'b'},
          ),
        ],
      );
      expect(report.running, 1);
      expect(report.requests, 1);
      expect(Uri.parse(report.location!).queryParameters['s'], 'b');
    }
  });

  test('local activity alone does not confirm a turn', () {
    final turn = working.copyWith(workObservedAt: DateTime(2025));
    DateTime? time;
    summarizeAgentActivity(
      sessions: [turn.copyWith(lastActivityAt: clock.now())],
      bridges: HostBridgeMetadata.empty,
      connectedHosts: const {1: HostNotificationPrefs()},
      workspaces: const [],
      onObservation: (date) => time = date,
    );
    expect(time, turn.workObservedAt);
  });

  test('busy references identify the right fork and preserve ambiguity', () {
    final a = fakeAcpSession(
      key: fakeAcpKey(acpSessionId: 'a'),
      status: AcpConnectionStatus.detached,
    );
    final b = a.copyWith(key: fakeAcpKey(acpSessionId: 'b'));
    AgentActivitySummary busy(Set<String> ids, {bool attached = false}) =>
        _summary(
          sessions: [
            a,
            if (attached) b.copyWith(status: AcpConnectionStatus.ready) else b,
          ],
          bridges: [
            _bridge('bridge-1', primary: 'b', turns: ids.length, busy: ids),
          ],
        );
    for (final attached in [false, true]) {
      final report = busy({'a'}, attached: attached);
      expect(report.running, 1);
      expect(Uri.parse(report.location!).queryParameters['s'], 'a');
    }
    expect(busy({'a', 'b'}).running, 2);
    expect(busy({'a', 'b'}).location, isNull);
    expect(busy({'unknown'}).location, isNull);
    final legacy = _summary(bridges: [_bridge('legacy', turns: 1)]);
    expect(legacy.running, 1);
    expect(legacy.location, isNull);
    expect(
      _summary(
        sessions: [a],
        bridges: [_bridge('bridge-1', primary: null, turns: 1)],
      ).location,
      contains('s=a'),
    );
  });

  test(
    'shared decisions count once and never pick a fork by iteration order',
    () {
      final a = waiting.copyWith(pendingPermissions: [_permission('one')]);
      final b = a.copyWith(
        key: fakeAcpKey(acpSessionId: 'b'),
        status: AcpConnectionStatus.detached,
      );
      for (final first in [
        a,
        a.copyWith(status: AcpConnectionStatus.detached),
      ]) {
        for (final sessions in [
          [first, b],
          [b, first],
        ]) {
          final report = _summary(
            sessions: sessions,
            bridges: [
              _bridge(
                'bridge-1',
                pending: 4,
                decisions: 2,
                clients: first.isLive ? 1 : 0,
              ),
            ],
          );
          expect(report.requests, 2);
          expect(report.location, isNull);
        }
      }
      final sibling = _summary(
        sessions: [fakeAcpSession()],
        bridges: [
          _bridge(
            'bridge-1',
            primary: 'b',
            pending: 3,
            decisions: 1,
            clients: 1,
          ),
        ],
      );
      expect(sibling.requests, 1);
      // No owner was reported. The setup session could be an idle sibling.
      expect(sibling.location, isNull);
    },
  );

  test('shared decisions exclude local writes from the typed subtotal', () {
    final writing = fakeAcpSession(
      pendingWrites: [
        AcpPendingWrite(
          requestKey: 'write',
          sessionId: 'session-1',
          path: 'private',
          contentByteLength: 1,
          requestedAt: DateTime(2026),
        ),
      ],
    );
    final result = _summary(
      sessions: [writing],
      bridges: [
        _bridge('bridge-1', primary: 'b', clients: 1, pending: 2, decisions: 1),
      ],
    );
    expect(result.requests, 2);
    expect(result.location, isNull);
  });

  test(
    'only explicit terminal signals count, once across shared workspaces',
    () {
      const windows = [
        TmuxWindow(
          index: 1,
          id: '@1',
          name: 'private',
          isActive: false,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            message: 'private',
          ),
        ),
        TmuxWindow(
          index: 2,
          id: '@2',
          name: 'private',
          isActive: false,
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.working,
          ),
        ),
        TmuxWindow(index: 3, name: 'private', isActive: true, idleSeconds: 0),
      ];
      final summary = _summary(windows: windows);
      expect(summary.requests, 1);
      expect(summary.running, 1);
      expect(
        Uri.parse(summary.location!).queryParameters['tmuxWindowId'],
        '@1',
      );
      expect(_summary(sessions: [waiting], windows: windows).location, isNull);
      expect(
        _summary(
          sessions: [waiting],
          windows: windows,
          prefs: const HostNotificationPrefs(agentAttention: false),
        ).requests,
        0,
      );
      expect(
        _summary(
          sessions: [working],
          windows: windows,
          prefs: const HostNotificationPrefs(agentFinished: false),
        ).running,
        0,
      );
    },
  );

  test(
    'the channel contains only counts and a random, expiring lookup key',
    () async {
      const channel = MethodChannel('xyz.depollsoft.monkeyssh/ssh_service');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      addTearDown(() {
        BackgroundSshService.debugIsSupportedPlatformOverride = null;
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
      });
      BackgroundSshService.debugIsSupportedPlatformOverride = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      final summary = _summary(
        sessions: [
          working.copyWith(
            pendingPermissions: [_permission('p')],
            awaitingElicitations: [_browser('private-id')],
          ),
        ],
      );
      final report = AgentActivityReport(summary);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await report.publish();
      expect(calls, isEmpty);
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await report.publish();
      expect(calls.single.method, 'updateAgentStatus');
      expect(calls.single.arguments, {
        'running': 0,
        'requests': 2,
        'tapId': report.tapId,
        'observedAtMs': report.observedAt.millisecondsSinceEpoch,
      });
      expect(report.tapId, hasLength(36));
      expect(report.resolve(report.tapId), summary.location);
      expect(report.resolve(AgentActivityReport(summary).tapId), isNull);
      expect(
        report.resolve(
          report.tapId,
          now: DateTime.now().add(const Duration(minutes: 2)),
        ),
        isNull,
      );
      await AgentActivityReport(_summary()).publish();
      expect(calls.last.arguments, {'running': 0, 'requests': 0});
      messenger.setMockMethodCallHandler(channel, null);
      expect(await BackgroundSshService.liveActivitiesEnabled(), isFalse);
    },
  );

  testWidgets('matching window IDs on edited SSH endpoints remain separate', (
    tester,
  ) async {
    final auth = _Auth();
    final enabled = _Enabled();
    final connections = _Connections();
    final manager = FakeAcpSessionManager();
    addTearDown(manager.dispose);
    final mux = MockMonkeyMuxService();
    void report(SshSession session) {
      session
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'workspace';
      when(() => mux.hasLiveControlChannel(session, 'workspace'))
          .thenReturn(true);
      when(
        () =>
            mux.windowStatusObservedAt(session.connectionId, 'workspace', '@1'),
      ).thenReturn(clock.now());
      when(() => mux.confirmedWindowSnapshot(session, 'workspace')).thenReturn((
        version: 1,
        windows: const [
          TmuxWindow(
            index: 1,
            name: 'private',
            id: '@1',
            isActive: true,
            programStatus: TerminalProgramStatus(
              state: TerminalProgramState.blocked,
            ),
          ),
        ],
      ));
    }

    report(connections.session);
    final container =
        ProviderContainer(
            overrides: [
              authStateProvider.overrideWith(() => auth),
              agentLiveActivityEnabledProvider.overrideWith(() => enabled),
              liveActivitiesAvailableProvider.overrideWith((_) async => true),
              activeSessionsProvider.overrideWith(() => connections),
              acpSessionManagerProvider.overrideWithValue(manager),
              hostNotificationPrefsProvider(1).overrideWith(
                (_) => Stream.value(const HostNotificationPrefs()),
              ),
              connectionBridgeListerProvider.overrideWithValue((_) async => []),
              monkeyMuxServiceProvider.overrideWithValue(mux),
            ],
          )
          ..read(authStateProvider)
          ..read(agentLiveActivityEnabledProvider);
    addTearDown(container.dispose);
    auth.current = AuthState.notConfigured;
    enabled.current = true;
    final activity = container.listen(agentActivityReportProvider, (_, _) {});
    await tester.pump(Duration.zero);
    final original = activity.read();
    expect(original.summary.requests, 1);
    expect(original.tapId, isNotNull);

    for (final port in [22, 2222]) {
      final session = SshSession(
        hostId: 1,
        connectionId: port,
        client: _Client(),
        config: SshConnectionConfig(
          hostname: 'secret.test',
          port: port,
          username: 'private',
        ),
      );
      report(session);
      connections.attach(session);
      await tester.pump(Duration.zero);
      final current = activity.read();
      if (port == 22) {
        expect(current.summary.requests, 1, reason: 'Same live workspace');
        expect(current.tapId, original.tapId);
      } else {
        expect(current.summary.requests, 2);
        expect(current.tapId, isNull);
        expect(current.resolve(original.tapId), isNull);
      }
    }
  });

  testWidgets(
    'a cached terminal report stays expired until the window is confirmed',
    (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final connections = _Connections();
      final session = connections.session
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'workspace';
      final manager = FakeAcpSessionManager();
      final mux = MockMonkeyMuxService();
      var reads = 0;
      when(() => mux.listWindows(session, 'workspace')).thenAnswer((_) async {
        reads++;
        return [];
      });
      final poll = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
      var observed = clock.now();
      when(() => mux.hasLiveControlChannel(session, 'workspace'))
          .thenReturn(true);
      when(() => mux.windowStatusObservedAt(42, 'workspace', '@7'))
          .thenAnswer((_) => observed);
      when(() => mux.confirmedWindowSnapshot(session, 'workspace')).thenReturn((
        version: 1,
        windows: const [
          TmuxWindow(
            index: 7,
            name: 'private',
            id: '@7',
            isActive: true,
            programStatus: TerminalProgramStatus(
              state: TerminalProgramState.working,
            ),
          ),
        ],
      ));
      addTearDown(manager.dispose);
      final container =
          ProviderContainer(
              overrides: [
                authStateProvider.overrideWith(() => auth),
                agentLiveActivityEnabledProvider.overrideWith(() => enabled),
                liveActivitiesAvailableProvider.overrideWith((_) async => true),
                activeSessionsProvider.overrideWith(() => connections),
                acpSessionManagerProvider.overrideWithValue(manager),
                hostNotificationPrefsProvider(1).overrideWith(
                  (_) => Stream.value(const HostNotificationPrefs()),
                ),
                connectionBridgeListerProvider.overrideWithValue(
                  (_) => poll.future,
                ),
                monkeyMuxServiceProvider.overrideWithValue(mux),
              ],
            )
            ..read(authStateProvider)
            ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final sub = container.listen(agentActivityReportProvider, (_, _) {});
      await tester.pump(Duration.zero);
      final before = sub.read();
      expect(before.summary.running, 1);
      expect(before.resolve(before.tapId), isNotNull);
      for (final lifecycle in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(lifecycle);
      }
      await tester.pump(const Duration(minutes: 3));
      for (final lifecycle in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(lifecycle);
      }
      expect(reads, 0, reason: 'Never check windows while suspended.');
      poll.complete([]);
      await tester.pump(Duration.zero);
      expect(reads, 1);
      await tester.pump(const Duration(seconds: 20));
      expect(sub.read().observedAt, before.observedAt);
      expect(sub.read().resolve(sub.read().tapId), isNull);
      expect(reads, 1, reason: 'An empty reply cannot create a poll loop.');
      observed = clock.now();
      await tester.pump(const Duration(seconds: 40));
      expect(sub.read().observedAt, observed);
      expect(sub.read().resolve(before.tapId), isNull);
      expect(sub.read().resolve(sub.read().tapId), before.summary.location);
      container.dispose();
    },
  );

  for (final protected in [false, true]) {
    testWidgets('resume never renews a suspended request without evidence '
        '(auto-lock: $protected)', (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final first = waiting.copyWith(
        lastActivityAt: clock.now(),
        pendingPermissions: [_permission('one')],
      );
      final manager = FakeAcpSessionManager(sessions: [first]);
      addTearDown(manager.dispose);
      final pendingPoll = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
      var polls = 0;
      final container =
          ProviderContainer(
              overrides: [
                authStateProvider.overrideWith(() => auth),
                autoLockTimeoutNotifierProvider.overrideWith(_Timeout.new),
                agentLiveActivityEnabledProvider.overrideWith(() => enabled),
                liveActivitiesAvailableProvider.overrideWith((_) async => true),
                activeSessionsProvider.overrideWith(_Connections.new),
                acpSessionManagerProvider.overrideWithValue(manager),
                hostNotificationPrefsProvider(1).overrideWith(
                  (_) => Stream.value(const HostNotificationPrefs()),
                ),
                connectionBridgeListerProvider.overrideWithValue((_) async {
                  if (++polls == 1) return [];
                  return pendingPoll.future;
                }),
              ],
            )
            ..read(authStateProvider)
            ..read(agentLiveActivityEnabledProvider);
      auth.current = protected ? AuthState.unlocked : AuthState.notConfigured;
      enabled.current = true;
      final sub = container.listen(agentActivityReportProvider, (_, _) {});
      await tester.pump(Duration.zero);
      final original = sub.read();
      final tap = original.tapId!;
      expect(original.resolve(tap), isNotNull);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump(const Duration(minutes: 3));
      expect(polls, 1);
      if (protected) auth.current = AuthState.locked;
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump(Duration.zero);
      if (protected) {
        expect(sub.read().summary.requests, 0);
        auth.current = AuthState.unlocked;
        await tester.pump(Duration.zero);
      }
      expect(sub.read().resolve(tap), isNull);
      expect(sub.read().observedAt, original.observedAt);
      expect(sub.read().resolve(sub.read().tapId), isNull);
      // Queuing a follow-up updates local activity but cannot confirm the card.
      manager.emit(
        AcpSessionManagerState(
          sessions: [first.copyWith(lastActivityAt: clock.now())],
        ),
      );
      await tester.pump(Duration.zero);
      expect(sub.read().observedAt, original.observedAt);
      // An unrelated poll and timer must not validate a cached local card.
      pendingPoll.complete([]);
      await tester.pump(const Duration(minutes: 1));
      expect(sub.read().observedAt, original.observedAt);
      expect(sub.read().resolve(sub.read().tapId), isNull);
      // The local client finally hears that the remote agent finished.
      manager.emit(AcpSessionManagerState(sessions: [fakeAcpSession()]));
      await tester.pump(Duration.zero);
      expect(sub.read().summary.requests, 0);
      expect(sub.read().resolve(tap), isNull);
      container.dispose();
    });
  }

  testWidgets(
    'hiding preserves the last report without continuing host polls',
    (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final connections = _Connections();
      final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
      var polls = 0;
      final resumed = Completer<List<MonkeyMuxAcpBridgeMetadata>>();
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith(() => auth),
          agentLiveActivityEnabledProvider.overrideWith(() => enabled),
          liveActivitiesAvailableProvider.overrideWith((_) async => true),
          activeSessionsProvider.overrideWith(() => connections),
          acpSessionManagerProvider.overrideWithValue(manager),
          hostNotificationPrefsProvider(1)
              .overrideWith((_) => Stream.value(const HostNotificationPrefs())),
          connectionBridgeListerProvider.overrideWithValue((_) async {
            polls++;
            if (polls > 1) return resumed.future;
            return [
              _bridge('detached', pending: 1, decisions: 1, owner: 'session-1'),
            ];
          }),
        ],
      );
      addTearDown(manager.dispose);

      container
        ..read(authStateProvider)
        ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final subscription = container.listen(
        agentActivityReportProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      final report = subscription.read();
      expect(report.summary.requests, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(connectionAttentionPollInterval * 3);
      manager.emit(
        AcpSessionManagerState(sessions: [fakeAcpSession(title: 'changed')]),
      );
      await tester.pump(Duration.zero);
      expect(polls, 1);
      expect(subscription.read(), same(report));
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            working.copyWith(
              lastActivityAt: clock.now(),
              workObservedAt: clock.now(),
            ),
          ],
        ),
      );
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.running, 1);
      expect(subscription.read().summary.requests, 1);
      expect(subscription.read().observedAt, report.observedAt);
      expect(subscription.read().tapId, report.tapId);
      manager.emit(AcpSessionManagerState(sessions: [fakeAcpSession()]));
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.requests, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      container.invalidate(liveActivitiesAvailableProvider);
      await tester.pump(Duration.zero);
      expect(polls, 2);
      expect(
        subscription.read().resolve(report.tapId),
        report.summary.location,
      );
      resumed.complete([]);
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.requests, 0);
      container.dispose();
    },
  );

  for (final retained in [false, true]) {
    test('activity-only polling starts, slows and stops on opt-out '
        '(retained Connections poller: $retained)', () {
      fakeAsync((time) {
        final auth = _Auth();
        final enabled = _Enabled();
        final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
        final calls = <Duration>[];
        final container =
            ProviderContainer(
                overrides: [
                  authStateProvider.overrideWith(() => auth),
                  agentLiveActivityEnabledProvider.overrideWith(() => enabled),
                  liveActivitiesAvailableProvider.overrideWith(
                    (_) async => true,
                  ),
                  activeSessionsProvider.overrideWith(_Connections.new),
                  acpSessionManagerProvider.overrideWithValue(manager),
                  hostNotificationPrefsProvider(1).overrideWith(
                    (_) => Stream.value(const HostNotificationPrefs()),
                  ),
                  connectionBridgeListerProvider.overrideWithValue((_) async {
                    calls.add(time.elapsed);
                    return [_bridge('other', pending: enabled.current ? 1 : 0)];
                  }),
                ],
              )
              ..read(authStateProvider)
              ..read(agentLiveActivityEnabledProvider);
        // A fresh startup has consent already set. The retained case
        // starts opted out and enables it after Connections is covered.
        auth.current = AuthState.notConfigured;
        enabled.current = !retained;
        expect(
          container.read(connectionBridgeMetadataProvider.exists),
          isFalse,
        );
        final activity = container.listen(
          agentActivityReportProvider,
          (_, _) {},
        );
        time.elapse(Duration.zero);
        if (retained) {
          final screen = container.listen(
            connectionBridgeMetadataProvider,
            (_, _) {},
          );
          time.elapse(Duration.zero);
          screen.close();
          // Past the 100 ms pause and two visible ticks, inside the 30 s retention.
          time.elapse(const Duration(seconds: 10));
          expect(calls, [Duration.zero]);
          // Reading the poller itself would create a transient listener.
          expect(
            container.read(connectionBridgeMetadataProvider.exists),
            isTrue,
          );
          enabled.current = true;
          time.elapse(Duration.zero);
        }
        final start = time.elapsed;
        expect(activity.read().summary.requests, 1);
        time.elapse(const Duration(seconds: 65));
        final expected = [
          if (retained) Duration.zero,
          start,
          start + const Duration(seconds: 30),
          start + const Duration(seconds: 60),
        ];
        expect(calls, expected);
        // Keep the app's listener and container alive after opt-out.
        enabled.current = false;
        time.elapse(const Duration(seconds: 1));
        expect(activity.read().summary.requests, 0);
        expect(container.read(activityBridgeReportsProvider.exists), isFalse);
        time.elapse(const Duration(minutes: 2));
        expect(
          calls,
          expected,
          reason: 'Opt-out stops SSH reads before disposal.',
        );
        activity.close();
        container.dispose();
        unawaited(manager.dispose());
      });
    });
  }

  testWidgets(
    'fresh foreground reports refresh at a bounded cadence and expire while hidden',
    (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final connections = _Connections();
      final manager = FakeAcpSessionManager(sessions: [fakeAcpSession()]);
      var polls = 0;
      final container = ProviderContainer(
        overrides: [
          authStateProvider.overrideWith(() => auth),
          agentLiveActivityEnabledProvider.overrideWith(() => enabled),
          liveActivitiesAvailableProvider.overrideWith((_) async => true),
          activeSessionsProvider.overrideWith(() => connections),
          acpSessionManagerProvider.overrideWithValue(manager),
          hostNotificationPrefsProvider(1)
              .overrideWith((_) => Stream.value(const HostNotificationPrefs())),
          connectionBridgeListerProvider.overrideWithValue((_) async {
            polls++;
            return [
              _bridge('other', pending: 1, decisions: 1, owner: 'session-1'),
            ];
          }),
        ],
      );
      addTearDown(manager.dispose);
      container
        ..read(authStateProvider)
        ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final subscription = container.listen(
        agentActivityReportProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      final initial = subscription.read();
      expect(initial.summary.requests, 1);
      expect(initial.tapId, isNotNull);
      await tester.pump(const Duration(seconds: 30));
      expect(polls, 2);
      expect(subscription.read(), same(initial));
      await tester.pump(const Duration(seconds: 90));
      final refreshed = subscription.read();
      expect(
        refreshed.observedAt,
        initial.observedAt.add(const Duration(minutes: 2)),
      );
      expect(refreshed.resolve(refreshed.tapId), initial.summary.location);
      expect(polls, 5);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 3));
      expect(polls, 5);
      expect(subscription.read().resolve(refreshed.tapId), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      final resumed = subscription.read();
      expect(resumed.tapId, isNot(refreshed.tapId));
      expect(resumed.resolve(resumed.tapId), initial.summary.location);
      final visible = container.listen(
        connectionBridgeMetadataProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      expect(polls, 7, reason: 'The visible surface refreshes immediately.');
      await tester.pump(connectionAttentionPollInterval);
      expect(polls, 8);
      visible.close();
      container.dispose();
    },
  );

  test('a muted host cannot take the tap from another host', () {
    final summary = summarizeAgentActivity(
      sessions: [
        waiting,
        working.copyWith(
          key: fakeAcpKey(acpSessionId: 'first'),
          awaitingElicitations: [_browser('shared')],
        ),
        working.copyWith(
          key: fakeAcpKey(acpSessionId: 'sibling'),
          awaitingElicitations: [_browser('shared')],
        ),
        working.copyWith(key: fakeAcpKey(hostId: 2)),
      ],
      bridges: HostBridgeMetadata.empty,
      connectedHosts: {
        1: _MutedPrefs(clock.now().add(const Duration(minutes: 1))),
        2: const HostNotificationPrefs(),
      },
      workspaces: const [],
    );
    expect(summary.requests, 0);
    expect(summary.running, 1);
    expect(Uri.parse(summary.location!).path, '/terminal/2');
  });

  testWidgets(
    'muting an active host clears the iOS report and revokes its tap through expiry',
    (tester) async {
      const channel = MethodChannel('xyz.depollsoft.monkeyssh/ssh_service');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      BackgroundSshService.debugIsSupportedPlatformOverride = true;
      addTearDown(() {
        BackgroundSshService.debugIsSupportedPlatformOverride = null;
        messenger.setMockMethodCallHandler(channel, null);
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });

      final prefs = StreamController<HostNotificationPrefs>();
      final manager = FakeAcpSessionManager(
        sessions: [
          waiting,
          working.copyWith(key: fakeAcpKey(bridgeId: 'second')),
        ],
      );
      final auth = _Auth();
      final enabled = _Enabled();
      addTearDown(prefs.close);
      addTearDown(manager.dispose);
      final container =
          ProviderContainer(
              overrides: [
                authStateProvider.overrideWith(() => auth),
                agentLiveActivityEnabledProvider.overrideWith(() => enabled),
                liveActivitiesAvailableProvider.overrideWith((_) async => true),
                activeSessionsProvider.overrideWith(_Connections.new),
                acpSessionManagerProvider.overrideWithValue(manager),
                hostNotificationPrefsProvider(1)
                    .overrideWith((_) => prefs.stream.distinct()),
                connectionBridgeListerProvider.overrideWithValue(
                  (_) async => [],
                ),
              ],
            )
            ..read(authStateProvider)
            ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final reports = container.listen(
        agentActivityReportProvider,
        (_, report) => unawaited(report.publish()),
        fireImmediately: true,
      );
      prefs.add(_MutedPrefs(clock.now()));
      await tester.pump(Duration.zero);
      final active = reports.read();
      final id = active.tapId!;
      expect(active.resolve(id), isNotNull);
      expect(calls.last.arguments, {
        'running': 1,
        'requests': 2,
        'tapId': id,
        'observedAtMs': active.observedAt.millisecondsSinceEpoch,
      });

      // No agent state changes. Only the effective host policy changes.
      final muted = _MutedPrefs(clock.now().add(const Duration(seconds: 30)));
      expect(muted.agentAttention && muted.agentFinished, isTrue);
      prefs.add(muted);
      await tester.pump(Duration.zero);
      expect(reports.read().resolve(id), isNull);
      expect(reports.read().tapId, isNull);
      expect(calls.last.arguments, {'running': 0, 'requests': 0});

      // No identifying fields or replacement tap while the phone is asleep.
      final cleared = calls.length;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 1));
      expect(calls, hasLength(cleared));
      expect(reports.read().resolve(id), isNull);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(Duration.zero);
      final restored = reports.read();
      expect(restored.summary, active.summary);
      expect(restored.resolve(id), isNull);
      expect(restored.resolve(restored.tapId), active.summary.location);
      expect(calls.last.arguments, containsPair('tapId', restored.tapId));
      expect(
        calls.map((call) => call.method),
        everyElement('updateAgentStatus'),
      );
      container.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'browser-only updates re-evaluate the digest and effective mute',
    (tester) async {
      final auth = _Auth();
      final enabled = _Enabled();
      final one = working.copyWith(awaitingElicitations: [_browser('one')]);
      final fork = one.copyWith(key: fakeAcpKey(acpSessionId: 'fork'));
      final manager = FakeAcpSessionManager(sessions: [one]);
      addTearDown(manager.dispose);
      final prefs = _MutedPrefs(clock.now().add(const Duration(minutes: 1)));
      final container =
          ProviderContainer(
              overrides: [
                authStateProvider.overrideWith(() => auth),
                agentLiveActivityEnabledProvider.overrideWith(() => enabled),
                liveActivitiesAvailableProvider.overrideWith((_) async => true),
                activeSessionsProvider.overrideWith(_Connections.new),
                acpSessionManagerProvider.overrideWithValue(manager),
                hostNotificationPrefsProvider(1)
                    .overrideWith((_) => Stream.value(prefs)),
                connectionBridgeListerProvider.overrideWithValue(
                  (_) async => [
                    _bridge(
                      'bridge-1',
                      pending: 1,
                      decisions: 1,
                      owner: 'session-1',
                      question: true,
                    ),
                  ],
                ),
              ],
            )
            ..read(authStateProvider)
            ..read(agentLiveActivityEnabledProvider);
      auth.current = AuthState.notConfigured;
      enabled.current = true;
      final subscription = container.listen(
        agentActivityReportProvider,
        (_, _) {},
      );
      await tester.pump(Duration.zero);
      expect(subscription.read().summary.requests, 0);
      expect(subscription.read().tapId, isNull);
      expect(container.read(activityBridgeReportsProvider.exists), isFalse);

      // The mute can expire without the preferences stream emitting a row.
      await tester.pump(const Duration(minutes: 1));
      expect(subscription.read().summary.requests, 1);
      expect(subscription.read().summary.running, 0);
      expect(subscription.read().tapId, isNotNull);

      Future<void> update(List<AcpSessionState> sessions, int requests) async {
        manager.emit(AcpSessionManagerState(sessions: sessions));
        await tester.pump(Duration.zero);
        expect(subscription.read().summary.requests, requests);
      }

      await update([
        one.copyWith(awaitingElicitations: [_browser('one'), _browser('two')]),
      ], 2);
      await update([one], 1);
      await update([one, fork], 1);
      // Same list lengths, but the second ID now names a different step.
      await update([
        one,
        fork.copyWith(awaitingElicitations: [_browser('two')]),
      ], 2);
      expect(subscription.read().tapId, isNull);
      await update([working], 0);
      expect(subscription.read().summary.running, 1);

      // The host still reports a request. Changing only the input lease
      // must withdraw the local target before the next bridge poll.
      final detached = one.copyWith(attached: false);
      await update([detached], 1);
      expect(subscription.read().tapId, isNotNull);
      await update([_heldElsewhere(detached)], 0);
      expect(subscription.read().tapId, isNull);
      await update([detached], 1);
      container.dispose();
    },
  );

  testWidgets('opt-in, OS permission, auth and connection gate updates', (
    tester,
  ) async {
    final auth = _Auth();
    final enabled = _Enabled();
    final connections = _Connections();
    final manager = FakeAcpSessionManager(
      sessions: [
        working.copyWith(
          lastActivityAt: clock.now(),
          workObservedAt: clock.now(),
        ),
      ],
    );
    var available = false;
    final container = ProviderContainer(
      overrides: [
        authStateProvider.overrideWith(() => auth),
        autoLockTimeoutNotifierProvider.overrideWith(_Timeout.new),
        agentLiveActivityEnabledProvider.overrideWith(() => enabled),
        liveActivitiesAvailableProvider.overrideWith((_) async => available),
        activeSessionsProvider.overrideWith(() => connections),
        acpSessionManagerProvider.overrideWithValue(manager),
        hostNotificationPrefsProvider(1)
            .overrideWith((_) => Stream.value(const HostNotificationPrefs())),
        connectionBridgeListerProvider.overrideWithValue((_) async => []),
      ],
    );
    addTearDown(manager.dispose);

    final reports = <AgentActivityReport>[];
    container.listen(
      agentActivityReportProvider,
      (_, next) => reports.add(next),
      fireImmediately: true,
    );
    expect(reports.single.summary.running, 0);
    expect(container.read(agentLiveActivityEnabledProvider), isFalse);
    auth.current = AuthState.unlocked;
    await tester.pump(Duration.zero);
    expect(container.read(activeSessionsProvider.exists), isFalse);
    enabled.current = true;
    await tester.pump(Duration.zero);
    expect(container.read(activeSessionsProvider.exists), isFalse);
    available = true;
    container.invalidate(liveActivitiesAvailableProvider);
    await tester.pump(Duration.zero);
    expect(reports.last.summary.running, 1);
    final initial = reports.last;
    await tester.pump(const Duration(seconds: 55));
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          working.copyWith(
            lastActivityAt: clock.now(),
            workObservedAt: clock.now(),
          ),
        ],
      ),
    );
    await tester.pump(const Duration(seconds: 5));
    expect(
      reports.last,
      same(initial),
      reason: 'A heartbeat alone cannot renew work.',
    );
    final updated = working.copyWith(
      lastActivityAt: clock.now(),
      workObservedAt: clock.now(),
    );
    manager.emit(AcpSessionManagerState(sessions: [updated]));
    await tester.pump(Duration.zero);
    final first = reports.last;
    expect(first.observedAt, updated.lastActivityAt);
    expect(first.resolve(first.tapId), initial.summary.location);
    manager.emit(
      AcpSessionManagerState(sessions: [updated.copyWith(title: 'private')]),
    );
    await tester.pump(Duration.zero);
    expect(reports.last, same(first));
    final one = updated.copyWith(awaitingElicitations: [_browser('one')]);
    manager.emit(
      AcpSessionManagerState(
        sessions: [
          one.copyWith(pendingPermissions: [_permission('p')]),
        ],
      ),
    );
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 2);
    expect(reports.last.protect, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    expect(reports.last.tapId, isNull);
    auth.current = AuthState.locked;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    expect(reports.last.tapId, isNull);
    auth.current = AuthState.unlocked;
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 2);
    enabled.current = false;
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    enabled.current = true;
    await tester.pump(Duration.zero);
    connections.dropConnection();
    await tester.pump(Duration.zero);
    expect(reports.last.summary.requests, 0);
    container.dispose();
  });
}
