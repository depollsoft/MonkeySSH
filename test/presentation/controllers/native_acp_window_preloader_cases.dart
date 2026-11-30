// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_concurrency_policy.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/presentation/controllers/native_acp_window_preloader.dart';

import '../../support/fake_acp_session_manager.dart';

const _hostId = 7;
const _provider = 'copilot-cli';

TmuxWindow _nativeWindow(int index, String bridgeId, {bool active = false}) =>
    TmuxWindow(
      index: index,
      name: 'native $index',
      isActive: active,
      currentPath: '/window/$index',
      nativeAcpBridgeId: bridgeId,
      nativeAcpProviderId: _provider,
    );

MonkeyMuxAcpBridgeMetadata _bridge(
  String id, {
  String? sessionId,
  int ageSeconds = 0,
  int pendingRequestCount = 0,
  bool reportsCwd = true,
  MonkeyMuxAcpLeaseHolder? writer,
  MonkeyMuxAcpProviderState state = MonkeyMuxAcpProviderState.running,
}) => MonkeyMuxAcpBridgeMetadata(
  id: id,
  providerId: _provider,
  sessionId: sessionId ?? 'session-$id',
  cwd: reportsCwd ? '/bridge/$id' : null,
  provider: 'Copilot CLI',
  commandHash: 'hash',
  state: state,
  clientCount: 0,
  pendingRequestCount: pendingRequestCount,
  inFlightTurnCount: 0,
  lastActivity: DateTime(
    2026,
    11,
    29,
    12,
  ).subtract(Duration(seconds: ageSeconds)),
  startedAt: DateTime(2026, 11, 29),
  nextSequence: 1,
  writer: writer,
);

AcpSessionState _session(
  String bridgeId, {
  required AcpConnectionStatus status,
  bool attached = true,
}) => AcpSessionState(
  key: AcpSessionKey.of(
    hostId: _hostId,
    providerId: _provider,
    bridgeId: bridgeId,
    acpSessionId: 'session-$bridgeId',
  ),
  providerLabel: 'Copilot CLI',
  cwd: '/tracked/$bridgeId',
  status: status,
  attached: attached,
  createdAt: DateTime(2026, 11, 29),
  lastActivityAt: DateTime(2026, 11, 29),
);

/// Registers tests for [NativeAcpWindowPreloader].
void registerPresentationControllersNativeAcpWindowPreloaderTests() {
  group('native_acp_window_preloader', () {
    late FakeAcpSessionManager manager;
    late bool canPreload;
    late Future<void>? Function() foregroundOpen;
    late NativeAcpWindowPreloader preloader;

    setUp(() {
      manager = FakeAcpSessionManager(isProUnlocked: true);
      canPreload = true;
      foregroundOpen = () => null;
      preloader = NativeAcpWindowPreloader(
        manager: manager,
        canPreload: (_) => canPreload,
        autoApprovePermissions: () => true,
        foregroundOpen: () => foregroundOpen(),
        waitForFrame: () async {},
        pause: Duration.zero,
        deviceLabel: () => 'iPhone',
        diagnostics: const NoopDiagnosticsLogger(),
      );
    });

    tearDown(() => preloader.dispose());

    void update(List<TmuxWindow> windows, {int connectionId = 1}) =>
        preloader.update(
          hostId: _hostId,
          connectionId: connectionId,
          windows: windows,
          fallbackWorkingDirectory: '/fallback',
        );

    List<String> reconnectedBridges() => [
      for (final call in manager.reconnects) call.bridgeId,
    ];

    test('attaches the current window first, then waiting and recent '
        'ones', () async {
      manager.remoteBridges = [
        _bridge('old', ageSeconds: 300),
        _bridge('current', ageSeconds: 600),
        _bridge('waiting', ageSeconds: 900, pendingRequestCount: 1),
        _bridge('recent', ageSeconds: 10),
      ];
      update([
        const TmuxWindow(index: 0, name: 'zsh', isActive: false),
        _nativeWindow(1, 'old'),
        _nativeWindow(2, 'current', active: true),
        _nativeWindow(3, 'waiting'),
        _nativeWindow(4, 'recent'),
      ]);
      await pumpEventQueue();

      expect(reconnectedBridges(), ['current', 'waiting', 'recent', 'old']);
      expect(manager.reconnectSelectOnSuccess, everyElement(isFalse));
      final first = manager.reconnects.first;
      expect(first.hostId, _hostId);
      expect(first.providerId, _provider);
      expect(first.acpSessionId, 'session-current');
      expect(first.cwd, '/bridge/current');
      expect(manager.reconnectKnownBridges.first?.id, 'current');
    });

    test('skips live, gone and unidentified windows', () async {
      manager
        ..remoteBridges = [
          _bridge('live'),
          _bridge('exited', state: MonkeyMuxAcpProviderState.exited),
          _bridge('anonymous', sessionId: ''),
          _bridge('remembered', sessionId: '', reportsCwd: false),
        ]
        ..recents = [
          AcpRecentSessionRef(
            hostId: _hostId,
            providerId: _provider,
            bridgeId: 'remembered',
            acpSessionId: 'recent-session',
            createdAt: DateTime(2026, 11, 29),
            lastActivityAt: DateTime(2026, 11, 29),
            cwd: '/recent',
          ),
        ]
        ..emit(
          AcpSessionManagerState(
            sessions: [_session('live', status: AcpConnectionStatus.ready)],
          ),
        );
      update([
        _nativeWindow(1, 'live'),
        _nativeWindow(2, 'exited'),
        _nativeWindow(3, 'anonymous'),
        _nativeWindow(4, 'remembered'),
        _nativeWindow(5, 'missing'),
      ]);
      await pumpEventQueue();

      expect(reconnectedBridges(), ['remembered']);
      expect(manager.reconnects.single.acpSessionId, 'recent-session');
      expect(manager.reconnects.single.cwd, '/recent');
    });

    test('leaves the input of another device that went quiet', () async {
      MonkeyMuxAcpLeaseHolder holder(String label, {required bool stale}) =>
          MonkeyMuxAcpLeaseHolder(
            label: label,
            lastActiveAt: DateTime(2026, 11, 29),
            stale: stale,
          );
      manager.remoteBridges = [
        _bridge('ipad-quiet', writer: holder('iPad', stale: true)),
        _bridge('ipad-active', writer: holder('iPad', stale: false)),
        _bridge('own-quiet', writer: holder('iPhone', stale: true)),
      ];
      update([
        _nativeWindow(1, 'ipad-quiet'),
        _nativeWindow(2, 'ipad-active'),
        _nativeWindow(3, 'own-quiet'),
      ]);
      await pumpEventQueue();

      // An active holder keeps its input; this device gets a read-only view.
      expect(
        reconnectedBridges(),
        unorderedEquals(['ipad-active', 'own-quiet']),
      );
    });

    test('reattaches a session this connection has not had live', () async {
      manager
        ..remoteBridges = [_bridge('parked', sessionId: '', reportsCwd: false)]
        ..emit(
          AcpSessionManagerState(
            sessions: [
              _session(
                'parked',
                status: AcpConnectionStatus.detached,
                attached: false,
              ),
            ],
          ),
        );
      update([_nativeWindow(1, 'parked')]);
      await pumpEventQueue();

      expect(reconnectedBridges(), ['parked']);
      expect(manager.reconnects.single.acpSessionId, 'session-parked');
      expect(manager.reconnects.single.cwd, '/tracked/parked');
    });

    test('waits for the foreground open to finish', () async {
      final opening = Completer<void>();
      foregroundOpen = () => opening.isCompleted ? null : opening.future;
      manager.remoteBridges = [_bridge('a')];
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      expect(manager.reconnects, isEmpty);

      opening.complete();
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a']);
    });

    test('tries a preempted window again and stops when blocked', () async {
      manager
        ..remoteBridges = [_bridge('a'), _bridge('b', ageSeconds: 5)]
        ..reconnectSessionResults.addAll([
          const AcpSessionLaunchFailed(null, acpBackgroundReconnectPreempted),
          AcpSessionLaunchBlocked(
            AcpConcurrencyRequiresChoice(blockingSessionKeys: const ['x']),
          ),
        ]);
      update([_nativeWindow(1, 'a'), _nativeWindow(2, 'b')]);
      await pumpEventQueue();
      // The preempted window goes again; the block stops the pass.
      expect(reconnectedBridges(), ['a', 'a']);

      // The blocked window is tried again with the next window list.
      update([_nativeWindow(1, 'a'), _nativeWindow(2, 'b')]);
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a', 'a', 'a', 'b']);
    });

    test('does not retry a window the user acted on', () async {
      manager
        ..remoteBridges = [_bridge('a')]
        ..reconnectSessionResults.add(
          const AcpSessionLaunchFailed(null, acpBackgroundReconnectSuperseded),
        );
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a']);
    });

    test('checks again before attaching after its lookups', () async {
      var checks = 0;
      preloader.dispose();
      preloader = NativeAcpWindowPreloader(
        manager: manager,
        // Allowed when the pass starts; locked by the time lookups finish.
        canPreload: (_) => ++checks <= 2,
        autoApprovePermissions: () => true,
        foregroundOpen: () => null,
        waitForFrame: () async {},
        pause: Duration.zero,
        deviceLabel: () => 'iPhone',
        diagnostics: const NoopDiagnosticsLogger(),
      );
      manager.remoteBridges = [_bridge('a')];
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      expect(checks, 3);
      expect(manager.reconnects, isEmpty);
    });

    test('attaches each window once per connection', () async {
      manager.remoteBridges = [_bridge('a')];
      final windows = [_nativeWindow(1, 'a')];
      update(windows);
      await pumpEventQueue();
      update(windows);
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a']);

      update(windows, connectionId: 2);
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a', 'a']);
    });

    test('leaves alone a window this connection already had live', () async {
      manager.remoteBridges = [_bridge('a')];
      update([const TmuxWindow(index: 0, name: 'zsh', isActive: true)]);
      // Let the state subscription start before the session goes live.
      await pumpEventQueue();
      manager.emit(
        AcpSessionManagerState(
          sessions: [_session('a', status: AcpConnectionStatus.ready)],
        ),
      );
      await pumpEventQueue();
      // The user detached it, or the app locked.
      manager.emit(
        AcpSessionManagerState(
          sessions: [
            _session(
              'a',
              status: AcpConnectionStatus.detached,
              attached: false,
            ),
          ],
        ),
      );
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      expect(manager.reconnects, isEmpty);
    });

    test('starts nothing until it may, then resumes', () async {
      canPreload = false;
      manager.remoteBridges = [_bridge('a')];
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      expect(manager.reconnects, isEmpty);

      canPreload = true;
      preloader.resume();
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a']);
    });

    test('stops when disposed', () async {
      final opening = Completer<void>();
      foregroundOpen = () => opening.isCompleted ? null : opening.future;
      manager.remoteBridges = [_bridge('a')];
      update([_nativeWindow(1, 'a')]);
      await pumpEventQueue();
      preloader.dispose();
      opening.complete();
      await pumpEventQueue();
      expect(manager.reconnects, isEmpty);
    });
  });
}
