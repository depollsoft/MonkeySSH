// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:fake_async/fake_async.dart';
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
  AcpDetachReason? detachReason,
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
  detachReason: detachReason,
  createdAt: DateTime(2026, 11, 29),
  lastActivityAt: DateTime(2026, 11, 29),
);

class _GatedBridgesManager extends FakeAcpSessionManager {
  _GatedBridgesManager() : super(isProUnlocked: true);

  final bridgesGate = Completer<void>();

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listRemoteBridges(int hostId) async {
    await bridgesGate.future;
    return remoteBridges;
  }
}

class _FailingRecentsManager extends FakeAcpSessionManager {
  _FailingRecentsManager() : super(isProUnlocked: true);

  @override
  Future<List<AcpRecentSessionRef>> loadRecentSessions() async =>
      throw StateError('database closed');
}

class _FlakyBridgesManager extends FakeAcpSessionManager {
  _FlakyBridgesManager() : super(isProUnlocked: true);

  bool failNextList = false;
  int listCalls = 0;

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listRemoteBridges(int hostId) async {
    listCalls++;
    if (failNextList) {
      throw StateError('transient bridge list failure');
    }
    return remoteBridges;
  }
}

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
      expect(manager.reconnectConnectionIds, [1]);
      expect(manager.reconnects.single.acpSessionId, 'recent-session');
      expect(manager.reconnects.single.cwd, '/recent');
    });

    test('leaves the input of another device alone', () async {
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

      // Only this device's own earlier lease is taken back. A fresh lease of
      // another device can go quiet before the attach lands.
      expect(reconnectedBridges(), ['own-quiet']);
    });

    test('joins a chat another device shares', () async {
      manager.remoteBridges = [
        _bridge(
          'shared',
          writer: MonkeyMuxAcpLeaseHolder(
            label: 'iPad',
            lastActiveAt: DateTime(2026, 11, 29),
            stale: false,
            shared: true,
          ),
        ),
      ];
      update([_nativeWindow(1, 'shared')]);
      await pumpEventQueue();

      expect(reconnectedBridges(), ['shared']);
    });

    test('reattaches a session the lost connection detached', () async {
      manager
        ..remoteBridges = [_bridge('parked', sessionId: '', reportsCwd: false)]
        ..emit(
          AcpSessionManagerState(
            sessions: [
              _session(
                'parked',
                status: AcpConnectionStatus.detached,
                attached: false,
                detachReason: AcpDetachReason.connectionLost,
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

    test(
      'recovers locally tracked rows missing from the server window list',
      () async {
        AcpSessionState lost(String bridgeId) => _session(
          bridgeId,
          status: AcpConnectionStatus.detached,
          attached: false,
          detachReason: AcpDetachReason.connectionLost,
        );
        final first = lost('first');
        final second = lost('second');
        manager
          ..remoteBridges = [
            _bridge('current'),
            _bridge('first', sessionId: 'other-session-on-the-bridge'),
            _bridge('second'),
            _bridge('manual'),
            _bridge('untracked'),
            _bridge(
              'elsewhere',
              writer: MonkeyMuxAcpLeaseHolder(
                label: 'iPad',
                lastActiveAt: DateTime(2026),
                stale: true,
              ),
            ),
          ]
          ..emit(
            AcpSessionManagerState(
              sessions: [
                lost('current'),
                first,
                second,
                lost('gone'),
                lost('elsewhere'),
                lost('manual').copyWith(detachReason: AcpDetachReason.user),
              ],
            ),
          );
        final windows = [_nativeWindow(0, 'current', active: true)];
        update(windows);
        await pumpEventQueue();
        update(windows);
        await pumpEventQueue();

        expect(reconnectedBridges(), ['current', 'first', 'second']);
        expect(manager.reconnects[1].acpSessionId, first.key.acpSessionId);
        expect(manager.reconnects[1].cwd, first.cwd);
        expect(manager.reconnects[2].acpSessionId, second.key.acpSessionId);
        expect(manager.reconnectSelectOnSuccess, everyElement(isFalse));
        final stillWanted = manager.reconnectStillWanted[1]!;
        expect(stillWanted(), isTrue);
        manager.emit(AcpSessionManagerState(sessions: [second]));
        expect(stillWanted(), isFalse);
      },
    );

    test(
      'a server window removed mid-pass does not become a local target',
      () async {
        manager
          ..remoteBridges = [_bridge('removed')]
          ..emit(
            AcpSessionManagerState(
              sessions: [
                _session(
                  'removed',
                  status: AcpConnectionStatus.detached,
                  attached: false,
                  detachReason: AcpDetachReason.connectionLost,
                ),
              ],
            ),
          );
        final opening = Completer<void>();
        foregroundOpen = () => opening.isCompleted ? null : opening.future;
        update([_nativeWindow(1, 'removed')]);
        update([]);
        opening.complete();
        await pumpEventQueue();
        expect(manager.reconnects, isEmpty);
      },
    );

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

    test('tries a deferred window again and stops when blocked', () async {
      manager
        ..remoteBridges = [_bridge('a'), _bridge('b', ageSeconds: 5)]
        ..reconnectSessionResults.addAll([
          const AcpSessionLaunchFailed(null, acpBackgroundReconnectDeferred),
          AcpSessionLaunchBlocked(
            AcpConcurrencyRequiresChoice(blockingSessionKeys: const ['x']),
          ),
        ]);
      update([_nativeWindow(1, 'a'), _nativeWindow(2, 'b')]);
      await pumpEventQueue();
      // The deferred window goes again; the block stops the pass.
      expect(reconnectedBridges(), ['a', 'a']);

      // The blocked window is tried again with the next window list.
      update([_nativeWindow(1, 'a'), _nativeWindow(2, 'b')]);
      await pumpEventQueue();
      expect(reconnectedBridges(), ['a', 'a', 'a', 'b']);
    });

    group('over a connection that carries several chats', () {
      late _FlakyBridgesManager shared;
      late int limit;
      late String? foregroundBridge;
      late DateTime now;
      late NativeAcpWindowPreloader together;

      setUp(() {
        shared = _FlakyBridgesManager();
        limit = 2;
        foregroundBridge = null;
        now = DateTime(2026, 12, 24, 12);
        together = NativeAcpWindowPreloader(
          manager: shared,
          canPreload: (_) => canPreload,
          autoApprovePermissions: () => true,
          foregroundOpen: () => foregroundOpen(),
          foregroundBridgeId: () => foregroundBridge,
          concurrentAttaches: (_) => limit,
          waitForFrame: () async {},
          // A lone attach would never get past this.
          pause: const Duration(hours: 1),
          foregroundHeadStart: const Duration(milliseconds: 20),
          clock: () => now,
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
      });

      tearDown(() {
        together.dispose();
        shared.dispose();
      });

      void updateShared(List<String> bridgeIds, {int connectionId = 1}) {
        shared.remoteBridges = [
          for (final (index, id) in bridgeIds.indexed)
            _bridge(id, ageSeconds: index),
        ];
        for (final id in bridgeIds) {
          shared.reconnectOutcomes.putIfAbsent(id, Completer.new);
        }
        together.update(
          hostId: _hostId,
          connectionId: connectionId,
          windows: [
            for (final (index, id) in bridgeIds.indexed)
              _nativeWindow(index, id),
          ],
          fallbackWorkingDirectory: '/fallback',
        );
      }

      List<String> attached() => [
        for (final call in shared.reconnects) call.bridgeId,
      ];

      void finish(
        String bridgeId, [
        AcpSessionLaunchResult result = const AcpSessionLaunchFailed(
          null,
          AcpSessionError(kind: AcpSessionErrorKind.unknown, message: 'done'),
        ),
      ]) => shared.reconnectOutcomes[bridgeId]!.complete(result);

      test('attaches them together, up to the limit, from one list', () async {
        updateShared(['a', 'b', 'c', 'd']);
        await pumpEventQueue();
        expect(attached(), ['a', 'b']);

        // Whichever is ready first makes room for the next.
        finish('b');
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c']);
        finish('a');
        finish('c');
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c', 'd']);
        expect(shared.listCalls, 1);
        finish('d');
      });

      test('asks for the bridges again once the list is old', () async {
        updateShared(['a', 'b', 'c']);
        await pumpEventQueue();
        now = now.add(const Duration(seconds: 4));
        // Another device took its input since.
        shared.remoteBridges = [
          _bridge(
            'c',
            writer: MonkeyMuxAcpLeaseHolder(
              label: 'iPad',
              lastActiveAt: now,
              stale: false,
            ),
          ),
        ];
        finish('a');
        await pumpEventQueue();
        expect(shared.listCalls, 2);
        expect(attached(), ['a', 'b']);
        finish('b');
      });

      test('a window that appears meanwhile does not wait for them', () async {
        updateShared(['a']);
        await pumpEventQueue();
        expect(attached(), ['a']);

        updateShared(['a', 'new']);
        await pumpEventQueue();
        expect(attached(), ['a', 'new']);
        // The first list was asked for before that window existed.
        expect(shared.listCalls, 2);
        finish('a');
        finish('new');
      });

      test('goes on while the user waits for one, and leaves that one '
          'alone', () async {
        final opening = Completer<void>();
        foregroundOpen = () => opening.isCompleted ? null : opening.future;
        foregroundBridge = 'a';
        limit = 3;
        updateShared(['a', 'b', 'c']);
        await pumpEventQueue();
        // What the user waits for goes first, for a moment.
        expect(attached(), isEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await pumpEventQueue();
        expect(attached(), ['b', 'c']);
        finish('b');
        finish('c');
        await pumpEventQueue();
        expect(attached(), ['b', 'c']);

        // The user left it before it attached.
        opening.complete();
        await pumpEventQueue();
        expect(attached(), ['b', 'c', 'a']);
        finish('a');
      });

      test('lets the chat the user opens load alone, but not for ever', () {
        for (final (opensAfter, othersAfter) in [
          // Its history takes a while on a slow connection.
          (const Duration(seconds: 12), const Duration(seconds: 12)),
          // Its agent never answers.
          (null, const Duration(seconds: 30)),
        ]) {
          fakeAsync((async) {
            final manager = _FlakyBridgesManager()
              ..remoteBridges = [_bridge('a'), _bridge('b')]
              ..reconnectOutcomes['a'] = Completer()
              ..reconnectOutcomes['b'] = Completer();
            final opening = Completer<void>();
            final preloader =
                NativeAcpWindowPreloader(
                  manager: manager,
                  canPreload: (_) => true,
                  autoApprovePermissions: () => true,
                  foregroundOpen: () =>
                      opening.isCompleted ? null : opening.future,
                  foregroundBridgeId: () => opening.isCompleted ? null : 'a',
                  concurrentAttaches: (_) => nativeAcpConcurrentAttaches,
                  waitForFrame: () async {},
                  deviceLabel: () => 'iPhone',
                  diagnostics: const NoopDiagnosticsLogger(),
                )..update(
                  hostId: _hostId,
                  connectionId: 1,
                  windows: [_nativeWindow(1, 'a'), _nativeWindow(2, 'b')],
                  fallbackWorkingDirectory: '/fallback',
                );
            if (opensAfter != null) Timer(opensAfter, opening.complete);

            async.elapse(othersAfter - const Duration(milliseconds: 1));
            expect(manager.reconnects, isEmpty);
            async.elapse(const Duration(milliseconds: 1));
            expect(
              manager.reconnects.map((call) => call.bridgeId),
              contains('b'),
            );

            preloader.dispose();
            manager.dispose();
            async.flushMicrotasks();
            expect(async.pendingTimers, isEmpty);
          });
        }
      });

      test('gives the user no head start they do not need', () async {
        together.dispose();
        together = NativeAcpWindowPreloader(
          manager: shared,
          canPreload: (_) => true,
          autoApprovePermissions: () => true,
          foregroundOpen: () => foregroundOpen(),
          concurrentAttaches: (_) => limit,
          waitForFrame: () async {},
          foregroundHeadStart: const Duration(hours: 1),
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        final opening = Completer<void>();
        foregroundOpen = () => opening.isCompleted ? null : opening.future;
        updateShared(['a']);
        await pumpEventQueue();
        expect(attached(), isEmpty);
        opening.complete();
        await pumpEventQueue();
        expect(attached(), ['a']);
        finish('a');
      });

      test('starts no more once there is no room for another', () async {
        limit = 3;
        updateShared(['a', 'b', 'c', 'd']);
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c']);
        finish(
          'b',
          AcpSessionLaunchBlocked(
            AcpConcurrencyRequiresChoice(blockingSessionKeys: const ['x']),
          ),
        );
        await pumpEventQueue();
        finish('a');
        finish('c');
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c']);

        // The next window list tries the ones left again.
        shared.reconnectOutcomes['b'] = Completer();
        updateShared(['a', 'b', 'c', 'd']);
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c', 'b', 'd']);
        finish('b');
        finish('d');
      });

      test('pauses with the app and picks up where it was', () async {
        updateShared(['a', 'b', 'c']);
        await pumpEventQueue();
        canPreload = false;
        finish('a');
        await pumpEventQueue();
        expect(attached(), ['a', 'b']);

        // Another is still attaching, so the pass never ended.
        canPreload = true;
        together.resume();
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'c']);
        finish('b');
        finish('c');
      });

      test('starts over on a new connection while old attaches '
          'end', () async {
        updateShared(['a', 'b', 'c']);
        await pumpEventQueue();
        expect(attached(), ['a', 'b']);

        updateShared(['a', 'b', 'c'], connectionId: 2);
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'a', 'b']);
        expect(shared.reconnectStillWanted.first!(), isFalse);
        expect(shared.reconnectStillWanted.last!(), isTrue);
        finish('a');
        finish('b');
        await pumpEventQueue();
        expect(attached(), ['a', 'b', 'a', 'b', 'c']);
        finish('c');
      });

      test('attaches one at a time once the host cannot carry more', () async {
        limit = 1;
        updateShared(['a', 'b']);
        await pumpEventQueue();
        // Held by the pause before a lone attach.
        expect(attached(), isEmpty);
      });
    });

    test('does not retry a window the user acted on', () async {
      manager
        ..remoteBridges = [_bridge('a')]
        ..reconnectSessionResults.add(
          const AcpSessionLaunchFailed(null, acpBackgroundReconnectCancelled),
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

    test('leaves a window detached by the user or the lock alone', () async {
      manager
        ..remoteBridges = [
          _bridge('user'),
          _bridge('lock'),
          _bridge('failed'),
          _bridge('held'),
        ]
        ..emit(
          AcpSessionManagerState(
            sessions: [
              _session(
                'user',
                status: AcpConnectionStatus.detached,
                attached: false,
                detachReason: AcpDetachReason.user,
              ),
              _session(
                'lock',
                status: AcpConnectionStatus.detached,
                attached: false,
                detachReason: AcpDetachReason.authLock,
              ),
              _session('failed', status: AcpConnectionStatus.failed),
              // A read-only view of a chat another device holds.
              _session(
                'held',
                status: AcpConnectionStatus.detached,
                attached: false,
              ),
            ],
          ),
        );
      update([
        _nativeWindow(1, 'user'),
        _nativeWindow(2, 'lock'),
        _nativeWindow(3, 'failed'),
        _nativeWindow(4, 'held'),
      ]);
      await pumpEventQueue();
      expect(manager.reconnects, isEmpty);
    });

    test('checks the window again after looking up its bridge', () async {
      final gated = _GatedBridgesManager()..remoteBridges = [_bridge('a')];
      addTearDown(gated.dispose);
      final checked = NativeAcpWindowPreloader(
        manager: gated,
        canPreload: (_) => true,
        autoApprovePermissions: () => true,
        foregroundOpen: () => null,
        waitForFrame: () async {},
        pause: Duration.zero,
        deviceLabel: () => 'iPhone',
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(checked.dispose);
      checked.update(
        hostId: _hostId,
        connectionId: 1,
        windows: [_nativeWindow(1, 'a')],
        fallbackWorkingDirectory: '/fallback',
      );
      await pumpEventQueue();

      // While the lookup runs, the user opens the window and detaches it.
      gated.emit(
        AcpSessionManagerState(
          sessions: [
            _session(
              'a',
              status: AcpConnectionStatus.detached,
              attached: false,
              detachReason: AcpDetachReason.user,
            ),
          ],
        ),
      );
      gated.bridgesGate.complete();
      await pumpEventQueue();
      expect(gated.reconnects, isEmpty);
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

    test(
      'lets the manager ask again whether an attach is still wanted',
      () async {
        manager.remoteBridges = [_bridge('a')];
        update([_nativeWindow(1, 'a')]);
        await pumpEventQueue();
        final stillWanted = manager.reconnectStillWanted.single!;
        expect(stillWanted(), isTrue);

        // The app went to the background while the attach waited its turn.
        canPreload = false;
        expect(stillWanted(), isFalse);
        canPreload = true;
        // The window closed while the attach waited; a shell window stays.
        const shell = TmuxWindow(index: 0, name: 'shell', isActive: true);
        update(const [shell]);
        expect(stillWanted(), isFalse);
        update([shell, _nativeWindow(1, 'a')]);
        expect(stillWanted(), isTrue);
        preloader.dispose();
        expect(stillWanted(), isFalse);
      },
    );

    test('leaves a window whose attach the user watched fail to the user', () {
      manager
        ..remoteBridges = [_bridge('a'), _bridge('b')]
        ..setupFailures[AcpSessionKey.of(
          hostId: _hostId,
          providerId: _provider,
          bridgeId: 'a',
          acpSessionId: 'session-a',
        ).value] = const AcpSetupFailure(
          error: AcpSessionError(
            kind: AcpSessionErrorKind.transport,
            message: 'closed',
          ),
          providerLabel: 'Copilot CLI',
        );
      update([_nativeWindow(1, 'a'), _nativeWindow(2, 'b')]);
      return pumpEventQueue().then((_) {
        expect(reconnectedBridges(), ['b']);
      });
    });

    test('skips a window whose recent sessions cannot be read', () async {
      final failing = _FailingRecentsManager()
        ..remoteBridges = [_bridge('a', sessionId: ''), _bridge('b')];
      addTearDown(failing.dispose);
      final checked = NativeAcpWindowPreloader(
        manager: failing,
        canPreload: (_) => true,
        autoApprovePermissions: () => true,
        foregroundOpen: () => null,
        waitForFrame: () async {},
        pause: Duration.zero,
        deviceLabel: () => 'iPhone',
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(checked.dispose);
      checked.update(
        hostId: _hostId,
        connectionId: 1,
        windows: [_nativeWindow(1, 'a'), _nativeWindow(2, 'b')],
        fallbackWorkingDirectory: '/fallback',
      );
      await pumpEventQueue();
      expect([for (final call in failing.reconnects) call.bridgeId], ['b']);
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

    test(
      'retries a freshly created native window after its session initializes',
      () async {
        preloader.dispose();
        var now = DateTime(2026, 12, 8, 12);
        preloader = NativeAcpWindowPreloader(
          manager: manager,
          canPreload: (_) => canPreload,
          autoApprovePermissions: () => true,
          foregroundOpen: () => null,
          waitForFrame: () async {},
          pause: Duration.zero,
          unidentifiedRetryDelays: const [
            Duration(milliseconds: 20),
            Duration(milliseconds: 20),
          ],
          clock: () => now,
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        manager.remoteBridges = [_bridge('fresh', sessionId: '')];
        update([_nativeWindow(1, 'fresh')]);
        await pumpEventQueue();
        expect(manager.reconnects, isEmpty);

        // Session finishes initializing on the remote bridge without any new
        // window_updated event.
        manager.remoteBridges = [_bridge('fresh', sessionId: 'sess-fresh')];
        now = now.add(const Duration(milliseconds: 25));
        await Future<void>.delayed(const Duration(milliseconds: 35));
        await pumpEventQueue();

        expect(reconnectedBridges(), ['fresh']);
        expect(manager.reconnects.single.acpSessionId, 'sess-fresh');
      },
    );

    test(
      'wakes immediately when a window update brings a session id or title',
      () async {
        // Initial window arrives before session/new finishes; cooldown is long
        // so only an event-driven wake can attach promptly.
        preloader.dispose();
        preloader = NativeAcpWindowPreloader(
          manager: manager,
          canPreload: (_) => canPreload,
          autoApprovePermissions: () => true,
          foregroundOpen: () => null,
          waitForFrame: () async {},
          pause: Duration.zero,
          unidentifiedRetryDelays: const [Duration(minutes: 5)],
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        manager.remoteBridges = [
          _bridge('by-session', sessionId: ''),
          _bridge('by-title', sessionId: ''),
        ];
        final w1 = _nativeWindow(1, 'by-session');
        final w2 = _nativeWindow(2, 'by-title');
        update([w1, w2]);
        await pumpEventQueue();
        expect(manager.reconnects, isEmpty);

        // Window 1 gets nativeAcpSessionId from MonkeyMux window_updated;
        // Window 2 simulates an older MonkeyMux that only broadcasts a title.
        manager.remoteBridges = [
          _bridge('by-session', sessionId: ''),
          _bridge('by-title', sessionId: 'sess-by-title'),
        ];
        update([
          const TmuxWindow(
            index: 1,
            name: 'native 1',
            isActive: false,
            currentPath: '/window/1',
            nativeAcpBridgeId: 'by-session',
            nativeAcpProviderId: _provider,
            nativeAcpSessionId: 'sess-by-window',
          ),
          const TmuxWindow(
            index: 2,
            name: 'native 2',
            isActive: false,
            currentPath: '/window/2',
            agentSessionTitle: 'Meaning of Life',
            nativeAcpBridgeId: 'by-title',
            nativeAcpProviderId: _provider,
          ),
        ]);
        await pumpEventQueue();

        expect(reconnectedBridges(), ['by-session', 'by-title']);
        expect(manager.reconnects[0].acpSessionId, 'sess-by-window');
        expect(manager.reconnects[1].acpSessionId, 'sess-by-title');
      },
    );

    test(
      'stops timer retries after exhausting budget but still wakes on session '
      'update',
      () async {
        preloader.dispose();
        var now = DateTime(2026, 12, 8, 12);
        preloader = NativeAcpWindowPreloader(
          manager: manager,
          canPreload: (_) => canPreload,
          autoApprovePermissions: () => true,
          foregroundOpen: () => null,
          waitForFrame: () async {},
          pause: Duration.zero,
          unidentifiedRetryDelays: const [Duration(milliseconds: 10)],
          clock: () => now,
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        manager.remoteBridges = [_bridge('slow', sessionId: '')];
        update([_nativeWindow(1, 'slow')]);
        await pumpEventQueue();

        // Advance past the single retry window; still anonymous so timer
        // retries stop.
        now = now.add(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await pumpEventQueue();
        expect(manager.reconnects, isEmpty);

        // Even after timer retries stopped, a late nativeAcpSessionId wakes it.
        manager.remoteBridges = [_bridge('slow', sessionId: 'sess-late')];
        update([
          const TmuxWindow(
            index: 1,
            name: 'native 1',
            isActive: false,
            currentPath: '/window/1',
            nativeAcpBridgeId: 'slow',
            nativeAcpProviderId: _provider,
            nativeAcpSessionId: 'sess-late',
          ),
        ]);
        await pumpEventQueue();
        expect(reconnectedBridges(), ['slow']);
        expect(manager.reconnects.single.acpSessionId, 'sess-late');
      },
    );

    test(
      'advances retry backoff when a scheduled retry hits a transient bridge '
      'list error',
      () async {
        final flaky = _FlakyBridgesManager()
          ..remoteBridges = [_bridge('flaky', sessionId: '')];
        addTearDown(flaky.dispose);
        var now = DateTime(2026, 12, 8, 12);
        final checked = NativeAcpWindowPreloader(
          manager: flaky,
          canPreload: (_) => true,
          autoApprovePermissions: () => true,
          foregroundOpen: () => null,
          waitForFrame: () async {},
          pause: Duration.zero,
          unidentifiedRetryDelays: const [
            Duration(milliseconds: 15),
            Duration(milliseconds: 20),
          ],
          clock: () => now,
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        addTearDown(checked.dispose);

        // Initial check sees empty sessionId and arms the first retry timer.
        checked.update(
          hostId: _hostId,
          connectionId: 1,
          windows: [_nativeWindow(1, 'flaky')],
          fallbackWorkingDirectory: '/fallback',
        );
        await pumpEventQueue();
        expect(flaky.listCalls, 1);
        expect(flaky.reconnects, isEmpty);

        // First scheduled retry encounters a transient bridge list error; it
        // must advance backoff and arm the second retry timer instead of
        // stranding the expired deadline.
        flaky.failNextList = true;
        now = now.add(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await pumpEventQueue();
        expect(flaky.listCalls, 2);
        expect(flaky.reconnects, isEmpty);

        // Bridge lookup recovers before the second scheduled retry fires.
        flaky
          ..failNextList = false
          ..remoteBridges = [_bridge('flaky', sessionId: 'sess-recovered')];
        now = now.add(const Duration(milliseconds: 25));
        await Future<void>.delayed(const Duration(milliseconds: 35));
        await pumpEventQueue();

        expect(flaky.listCalls, 3);
        expect([for (final call in flaky.reconnects) call.bridgeId], ['flaky']);
        expect(flaky.reconnects.single.acpSessionId, 'sess-recovered');
      },
    );

    test(
      'preserves event-driven wakeups after bridge list errors exhaust retry '
      'budget',
      () async {
        final flaky = _FlakyBridgesManager()
          ..remoteBridges = [_bridge('exhausted', sessionId: '')];
        addTearDown(flaky.dispose);
        var now = DateTime(2026, 12, 8, 12);
        final checked = NativeAcpWindowPreloader(
          manager: flaky,
          canPreload: (_) => true,
          autoApprovePermissions: () => true,
          foregroundOpen: () => null,
          waitForFrame: () async {},
          pause: Duration.zero,
          unidentifiedRetryDelays: const [Duration(milliseconds: 15)],
          clock: () => now,
          deviceLabel: () => 'iPhone',
          diagnostics: const NoopDiagnosticsLogger(),
        );
        addTearDown(checked.dispose);

        checked.update(
          hostId: _hostId,
          connectionId: 1,
          windows: [_nativeWindow(1, 'exhausted')],
          fallbackWorkingDirectory: '/fallback',
        );
        await pumpEventQueue();
        expect(flaky.listCalls, 1);

        // The only scheduled retry fails lookup and exhausts the timer budget.
        flaky.failNextList = true;
        now = now.add(const Duration(milliseconds: 20));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await pumpEventQueue();
        expect(flaky.listCalls, 2);
        expect(flaky.reconnects, isEmpty);

        // No further timer retries fire after the budget is exhausted.
        now = now.add(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await pumpEventQueue();
        expect(flaky.listCalls, 2);

        // A later window update carrying a session id still wakes it up.
        flaky
          ..failNextList = false
          ..remoteBridges = [_bridge('exhausted', sessionId: 'sess-event')];
        checked.update(
          hostId: _hostId,
          connectionId: 1,
          windows: const [
            TmuxWindow(
              index: 1,
              name: 'native 1',
              isActive: false,
              currentPath: '/window/1',
              nativeAcpBridgeId: 'exhausted',
              nativeAcpProviderId: _provider,
              nativeAcpSessionId: 'sess-event',
            ),
          ],
          fallbackWorkingDirectory: '/fallback',
        );
        await pumpEventQueue();

        expect(
          [for (final call in flaky.reconnects) call.bridgeId],
          ['exhausted'],
        );
        expect(flaky.reconnects.single.acpSessionId, 'sess-event');
      },
    );
  });
}
