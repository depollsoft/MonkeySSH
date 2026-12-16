// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/app_review_demo_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_window_layout.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_screen_policy.dart';
import 'package:monkeyssh/presentation/widgets/connection_window_status.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_layout_controls.dart';

import '../../helpers/mocks.dart';

class _MockMonkeyMuxInstaller extends Mock
    implements MonkeyMuxInstallerService {}

class _MockStreamSink extends Mock implements StreamSink<Uint8List> {}

const _fakeInstallation = MonkeyMuxInstallation(
  executablePath: '/home/user/.monkeyssh/bin/monkeymux/0.1.295/monkeymux',
  version: '0.1.295',
  platform: 'linux-amd64',
);

SshSession _buildSession(
  MockSshClient client, {
  required int connectionId,
  int hostId = 1,
}) => SshSession(
  connectionId: connectionId,
  hostId: hostId,
  client: client,
  config: const SshConnectionConfig(
    hostname: 'example.test',
    port: 22,
    username: 'tester',
  ),
);

TmuxWindow _win(
  String id,
  int index,
  String name, {
  bool active = false,
  bool pinned = false,
  String? paneTitle,
}) => TmuxWindow(
  id: id,
  index: index,
  name: name,
  isActive: active,
  isPinned: pinned,
  paneTitle: paneTitle,
);

Map<String, Object?> _wireWin(
  String id,
  int index,
  String name, {
  bool active = false,
  bool pinned = false,
  String? paneTitle,
}) => <String, Object?>{
  'id': id,
  'index': index,
  'name': name,
  'active': active,
  if (pinned) 'pinned': true,
  'paneTitle': ?paneTitle,
  'currentCommand': 'zsh',
};

List<String> _ids(List<TmuxWindow>? windows) => [
  for (final window in windows ?? const <TmuxWindow>[]) window.id ?? '',
];

List<bool> _pins(List<TmuxWindow>? windows) => [
  for (final window in windows ?? const <TmuxWindow>[]) window.isPinned,
];

List<int> _indices(List<TmuxWindow>? windows) => [
  for (final window in windows ?? const <TmuxWindow>[]) window.index,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(SshExecPriority.normal);
  });

  group('pure window layout helpers', () {
    test('projectMonkeyMuxWindowLayout applies pin, unpin, and move rules', () {
      final base = [
        _win('@1', 0, 'a', active: true),
        _win('@2', 1, 'b'),
        _win('@3', 2, 'c'),
        _win('@4', 3, 'd'),
      ];

      // Pin @3 -> end of pinned (index 0); pin @4 -> after @3.
      final afterPins = projectMonkeyMuxWindowLayout(base, const [
        MonkeyMuxPinWindowIntent(requestId: 'r1', windowId: '@3', pinned: true),
        MonkeyMuxPinWindowIntent(requestId: 'r2', windowId: '@4', pinned: true),
      ]);
      expect(_ids(afterPins), ['@3', '@4', '@1', '@2']);
      expect(_pins(afterPins), [true, true, false, false]);
      expect(_indices(afterPins), [0, 1, 2, 3]);
      expect(afterPins.firstWhere((w) => w.id == '@1').isActive, isTrue);

      // Idempotent pin preserves position.
      final idempotent = projectMonkeyMuxWindowLayout(afterPins, const [
        MonkeyMuxPinWindowIntent(requestId: 'r3', windowId: '@3', pinned: true),
      ]);
      expect(identical(idempotent, afterPins), isTrue);

      // Move @4 before @3 in pinned, move @1 to end of unpinned (null).
      final afterMoves = projectMonkeyMuxWindowLayout(afterPins, const [
        MonkeyMuxMoveWindowIntent(
          requestId: 'm1',
          windowId: '@4',
          expectedPinned: true,
          beforeWindowId: '@3',
        ),
        MonkeyMuxMoveWindowIntent(
          requestId: 'm2',
          windowId: '@1',
          expectedPinned: false,
          beforeWindowId: null,
        ),
      ]);
      expect(_ids(afterMoves), ['@4', '@3', '@2', '@1']);
      expect(_pins(afterMoves), [true, true, false, false]);
      expect(_indices(afterMoves), [0, 1, 2, 3]);

      // Cross-partition move is ignored.
      final crossPartition = projectMonkeyMuxWindowLayout(afterMoves, const [
        MonkeyMuxMoveWindowIntent(
          requestId: 'm3',
          windowId: '@4',
          expectedPinned: true,
          beforeWindowId: '@2',
        ),
      ]);
      expect(identical(crossPartition, afterMoves), isTrue);

      // Unpin @4 inserts at start of unpinned.
      final unpinned = projectMonkeyMuxWindowLayout(afterMoves, const [
        MonkeyMuxPinWindowIntent(
          requestId: 'r4',
          windowId: '@4',
          pinned: false,
        ),
      ]);
      expect(_ids(unpinned), ['@3', '@4', '@2', '@1']);
      expect(_pins(unpinned), [true, false, false, false]);
    });

    test(
      'resolvePartitionMoveAnchor maps onReorderItem indices to ID anchors',
      () {
        final group = [
          _win('@1', 0, 'a'),
          _win('@2', 1, 'b'),
          _win('@3', 2, 'c'),
        ];

        // Move @1 (0) -> post-removal slot 1 (between @2 and @3 -> before @3).
        expect(resolvePartitionMoveAnchor(group, 0, 1), (
          isNoOp: false,
          beforeWindowId: '@3',
        ));
        // Move @1 (0) -> post-removal slot 2 (end -> null).
        expect(resolvePartitionMoveAnchor(group, 0, 2), (
          isNoOp: false,
          beforeWindowId: null,
        ));
        // Move @3 (2) -> post-removal slot 0 (before @1).
        expect(resolvePartitionMoveAnchor(group, 2, 0), (
          isNoOp: false,
          beforeWindowId: '@1',
        ));
        // No-op same slot.
        expect(resolvePartitionMoveAnchor(group, 1, 1), (
          isNoOp: true,
          beforeWindowId: null,
        ));
      },
    );

    test('resolveAdjacentMoveTarget respects partition boundaries', () {
      final windows = [
        _win('@1', 0, 'p1', pinned: true),
        _win('@2', 1, 'p2', pinned: true),
        _win('@3', 2, 'u1'),
        _win('@4', 3, 'u2'),
        _win('@5', 4, 'u3'),
      ];

      expect(resolveAdjacentMoveTarget(windows, '@1', delta: -1), isNull);
      expect(resolveAdjacentMoveTarget(windows, '@1', delta: 1), (
        expectedPinned: true,
        beforeWindowId: null,
      ));
      expect(resolveAdjacentMoveTarget(windows, '@2', delta: 1), isNull);
      expect(resolveAdjacentMoveTarget(windows, '@2', delta: -1), (
        expectedPinned: true,
        beforeWindowId: '@1',
      ));
      expect(resolveAdjacentMoveTarget(windows, '@3', delta: -1), isNull);
      expect(resolveAdjacentMoveTarget(windows, '@3', delta: 1), (
        expectedPinned: false,
        beforeWindowId: '@5',
      ));
      expect(resolveAdjacentMoveTarget(windows, '@4', delta: 1), (
        expectedPinned: false,
        beforeWindowId: null,
      ));
      expect(resolveAdjacentMoveTarget(windows, '@5', delta: 1), isNull);
    });
  });

  group('MonkeyMuxWindowLayoutController state machine', () {
    test('handles optimistic A+B, stale fetch, stale snapshot, broadcast-before-ACK, and remote edit without snap-back', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList([
          _win('@1', 0, 'one', active: true),
          _win('@2', 1, 'two'),
          _win('@3', 2, 'three'),
        ], orderRevision: 1);

      // Optimistic A (pin @3) then B (pin @2) before either settles.
      final afterA = controller.enqueueIntent(
        const MonkeyMuxPinWindowIntent(
          requestId: 'r1',
          windowId: '@3',
          pinned: true,
        ),
      );
      expect(_ids(afterA.displayed), ['@3', '@1', '@2']);
      expect(_pins(afterA.displayed), [true, false, false]);

      final afterB = controller.enqueueIntent(
        const MonkeyMuxPinWindowIntent(
          requestId: 'r2',
          windowId: '@2',
          pinned: true,
        ),
      );
      expect(_ids(afterB.displayed), ['@3', '@2', '@1']);
      expect(_pins(afterB.displayed), [true, true, false]);

      // Broadcast-before-ACK for r1 arrives at rev 2.
      final broadcastR1 = controller.applyConfirmedWindowList(
        [
          _win('@3', 0, 'three', pinned: true),
          _win('@1', 1, 'one', active: true),
          _win('@2', 2, 'two'),
        ],
        orderRevision: 2,
        appliedRequestId: 'r1',
      );
      expect(broadcastR1.accepted, isTrue);
      // Displayed still projects r2 on top of rev 2 (no snap-back!).
      expect(_ids(broadcastR1.displayed), ['@3', '@2', '@1']);
      expect(_pins(broadcastR1.displayed), [true, true, false]);

      // Old list_windows fetch from rev 1 arrives late -> rejected.
      final staleFetch = controller.applyConfirmedWindowList([
        _win('@1', 0, 'one', active: true),
        _win('@2', 1, 'two'),
        _win('@3', 2, 'three'),
      ], orderRevision: 1);
      expect(staleFetch.accepted, isFalse);
      expect(_ids(controller.displayedWindows), ['@3', '@2', '@1']);

      // Stale window_updated from rev 1 with an old index & closed window -> rejected.
      final staleClosed = controller.applyWindowSnapshot(
        _win('@99', 0, 'ghost'),
        orderRevision: 1,
      );
      expect(staleClosed.accepted, isFalse);
      expect(_ids(controller.displayedWindows), ['@3', '@2', '@1']);

      // Another client unpins @3 at rev 3 BEFORE r1's ACK arrives.
      // Because r1 was already broadcastIncorporated, r1 MUST NOT replay and
      // undo the remote unpin!
      final remoteMove = controller.applyConfirmedWindowList([
        _win('@3', 0, 'three'),
        _win('@1', 1, 'one', active: true),
        _win('@2', 2, 'two'),
      ], orderRevision: 3);
      expect(remoteMove.accepted, isTrue);
      // Only r2 (pin @2) projects onto rev 3 -> [@2(p), @3, @1].
      expect(_ids(remoteMove.displayed), ['@2', '@3', '@1']);
      expect(_pins(remoteMove.displayed), [true, false, false]);

      // Delayed ACK for r1 arrives at rev 2 <= confirmed 3: retires r1 without
      // overwriting rev 3.
      final ackR1 = controller.settleIntentSuccess('r1', [
        _win('@3', 0, 'three', pinned: true),
        _win('@1', 1, 'one', active: true),
        _win('@2', 2, 'two'),
      ], orderRevision: 2);
      expect(_ids(ackR1.displayed), ['@2', '@3', '@1']);
      expect(_pins(ackR1.displayed), [true, false, false]);
      expect(controller.confirmedOrderRevision, 3);
    });

    test('ACK-before-broadcast preserves fresher same-revision active state and metadata', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList([
          _win('@1', 0, 'one', active: true, paneTitle: 'old-title'),
          _win('@2', 1, 'two'),
        ], orderRevision: 1)
        ..enqueueIntent(
          const MonkeyMuxPinWindowIntent(
            requestId: 'r1',
            windowId: '@2',
            pinned: true,
          ),
        )
        // ACK arrives before broadcast at rev 2.
        ..settleIntentSuccess('r1', [
          _win('@2', 0, 'two', pinned: true),
          _win('@1', 1, 'one', active: true, paneTitle: 'old-title'),
        ], orderRevision: 2);
      expect(_ids(controller.displayedWindows), ['@2', '@1']);

      // Same-revision active_window_changed updates active to @2 + newer title.
      controller.applyConfirmedWindowList([
        _win('@2', 0, 'two', active: true, pinned: true, paneTitle: 'fresh'),
        _win('@1', 1, 'one', paneTitle: 'updated-title'),
      ], orderRevision: 2);
      expect(controller.displayedWindows!.first.paneTitle, 'fresh');
      expect(controller.displayedWindows!.first.isActive, isTrue);

      // Delayed companion window_list broadcast for r1 at rev 2 arrives later:
      // must NOT revert active state or newer titles.
      final delayedBroadcast = controller.applyConfirmedWindowList(
        [
          _win('@2', 0, 'two', pinned: true),
          _win('@1', 1, 'one', active: true, paneTitle: 'old-title'),
        ],
        orderRevision: 2,
        appliedRequestId: 'r1',
      );
      expect(delayedBroadcast.accepted, isTrue);
      expect(delayedBroadcast.incorporated, isFalse);
      expect(delayedBroadcast.changed, isFalse);
      final confirmation = controller.applyConfirmedWindowList(
        controller.confirmedWindows!,
        orderRevision: 2,
      );
      expect(confirmation.changed, isFalse);
      expect(confirmation.incorporated, isTrue);
      expect(controller.displayedWindows!.first.isActive, isTrue);
      expect(controller.displayedWindows!.first.paneTitle, 'fresh');
    });

    test('definitive error rolls back only failed intent and rebases later valid intent', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList([
          _win('@1', 0, 'one', active: true),
          _win('@2', 1, 'two'),
          _win('@3', 2, 'three'),
        ], orderRevision: 1)
        ..enqueueIntent(
          const MonkeyMuxPinWindowIntent(
            requestId: 'r1',
            windowId: '@2',
            pinned: true,
          ),
        )
        ..enqueueIntent(
          const MonkeyMuxPinWindowIntent(
            requestId: 'r2',
            windowId: '@3',
            pinned: true,
          ),
        );

      expect(_ids(controller.displayedWindows), ['@2', '@3', '@1']);

      final afterError = controller.settleIntentDefinitiveError('r1');
      expect(afterError.changed, isTrue);
      expect(_ids(afterError.displayed), ['@3', '@1', '@2']);
      expect(_pins(afterError.displayed), [true, false, false]);
    });

    test('unknown transport error clears pending ops and reconnect resets revision', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList([
          _win('@1', 0, 'one', active: true),
          _win('@2', 1, 'two'),
        ], orderRevision: 15)
        ..enqueueIntent(
          const MonkeyMuxPinWindowIntent(
            requestId: 'r1',
            windowId: '@2',
            pinned: true,
          ),
        );
      expect(_ids(controller.displayedWindows), ['@2', '@1']);

      controller.settleUnknownTransportError();
      expect(_ids(controller.displayedWindows), ['@1', '@2']);
      expect(controller.hasPendingIntents, isFalse);

      // Daemon restarts at rev 1.
      controller.resetForNewIncarnation();
      final fresh = controller.applyConfirmedWindowList([
        _win('@1', 0, 'restarted', active: true),
      ], orderRevision: 1);
      expect(fresh.accepted, isTrue);
      expect(controller.confirmedOrderRevision, 1);
      expect(_ids(fresh.displayed), ['@1']);
    });

    test('newer-revision window_updated preserves structure and flags reload', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList([
          _win('@1', 0, 'one', active: true, pinned: true),
          _win('@2', 1, 'two'),
        ], orderRevision: 2);

      final res = controller.applyWindowSnapshot(
        _win('@2', 0, 'two', pinned: true, paneTitle: 'busy'),
        orderRevision: 3,
      );
      expect(res.accepted, isTrue);
      expect(res.needsReload, isTrue);
      // Confirmed structure did not change from single-row frame, metadata did.
      expect(_ids(res.displayed), ['@1', '@2']);
      expect(_pins(res.displayed), [true, false]);
      expect(res.displayed![1].paneTitle, 'busy');
    });

    test('scopes revisions to serverId/connectionEpoch and rejects late frames from superseded daemons', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList(
          [_win('@1', 0, 'old-daemon', active: true)],
          serverId: 'srv-a',
          connectionEpoch: 1,
          orderRevision: 20,
          stateRevision: 40,
        );
      expect(controller.activeServerId, 'srv-a');
      expect(controller.confirmedOrderRevision, 20);

      // New daemon incarnation starts back at rev 1 on a newer epoch.
      final fresh = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'new-daemon', active: true)],
        serverId: 'srv-b',
        connectionEpoch: 2,
        orderRevision: 1,
        stateRevision: 1,
      );
      expect(fresh.accepted, isTrue);
      expect(controller.activeServerId, 'srv-b');
      expect(controller.confirmedOrderRevision, 1);
      expect(controller.displayedWindows!.single.name, 'new-daemon');

      // Late higher-revision reply from retired srv-a is rejected.
      final lateOld = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'ghost-old', active: true)],
        serverId: 'srv-a',
        connectionEpoch: 1,
        orderRevision: 25,
        stateRevision: 50,
      );
      expect(lateOld.accepted, isFalse);
      expect(controller.displayedWindows!.single.name, 'new-daemon');

      // Late lower-epoch frame from an unseen earlier daemon is also rejected.
      final staleEpoch = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'older-epoch', active: true)],
        serverId: 'srv-0',
        connectionEpoch: 1,
        orderRevision: 99,
        stateRevision: 99,
      );
      expect(staleEpoch.accepted, isFalse);
      expect(controller.activeServerId, 'srv-b');
    });

    test('advances active server epoch on same-daemon reconnect and does not regress it', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList(
          [_win('@1', 0, 'daemon-a-e1', active: true)],
          serverId: 'srv-a',
          connectionEpoch: 1,
          orderRevision: 10,
          stateRevision: 10,
        );

      // Reconnect to the same daemon at epoch 3.
      final reconnected = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'daemon-a-e3', active: true)],
        serverId: 'srv-a',
        connectionEpoch: 3,
        orderRevision: 12,
        stateRevision: 12,
      );
      expect(reconnected.accepted, isTrue);

      // Delayed frame from a previously unseen daemon at epoch 2 must be
      // rejected rather than retiring srv-a.
      final delayedOther = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'stale-daemon-b', active: true)],
        serverId: 'srv-b',
        connectionEpoch: 2,
        orderRevision: 1,
        stateRevision: 1,
      );
      expect(delayedOther.accepted, isFalse);
      expect(controller.activeServerId, 'srv-a');

      // An out-of-order epoch-1 frame from srv-a must not regress the epoch.
      final oldSameDaemon = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'daemon-a-old', active: true)],
        serverId: 'srv-a',
        connectionEpoch: 1,
        orderRevision: 11,
        stateRevision: 11,
      );
      expect(oldSameDaemon.accepted, isFalse);

      final delayedThird = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'stale-daemon-c', active: true)],
        serverId: 'srv-c',
        connectionEpoch: 2,
        orderRevision: 1,
        stateRevision: 1,
      );
      expect(delayedThird.accepted, isFalse);
      expect(controller.activeServerId, 'srv-a');

      // Subsequent fresh snapshots from srv-a remain accepted.
      final freshA = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'daemon-a-fresh', active: true)],
        serverId: 'srv-a',
        connectionEpoch: 3,
        orderRevision: 13,
        stateRevision: 13,
      );
      expect(freshA.accepted, isTrue);
      expect(controller.displayedWindows!.single.name, 'daemon-a-fresh');
    });

    test('lower-epoch frame from unseen daemon is rejected without permanently retiring it', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList(
          [_win('@1', 0, 'daemon-a', active: true)],
          serverId: 'srv-a',
          connectionEpoch: 2,
          orderRevision: 10,
          stateRevision: 10,
        );

      // Delayed epoch-1 channel opens after daemon A restarts as daemon B:
      // frame is rejected, but srv-b must not be permanently retired.
      final delayedEpoch1 = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'replacement-b-e1', active: true)],
        serverId: 'srv-b',
        connectionEpoch: 1,
        orderRevision: 1,
        stateRevision: 1,
      );
      expect(delayedEpoch1.accepted, isFalse);
      expect(controller.activeServerId, 'srv-a');

      // Fresh epoch-3 connection to replacement daemon B succeeds and retires A.
      final freshEpoch3 = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'replacement-b-e3', active: true)],
        serverId: 'srv-b',
        connectionEpoch: 3,
        orderRevision: 2,
        stateRevision: 2,
      );
      expect(freshEpoch3.accepted, isTrue);
      expect(controller.activeServerId, 'srv-b');
      expect(controller.displayedWindows!.single.name, 'replacement-b-e3');

      final lateA = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'ghost-a', active: true)],
        serverId: 'srv-a',
        connectionEpoch: 3,
        orderRevision: 99,
        stateRevision: 99,
      );
      expect(lateA.accepted, isFalse);
      expect(controller.activeServerId, 'srv-b');
    });

    test('rejects delayed unversioned frames from older epochs after newer daemon snapshot', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList(
          [
            _win('@2', 0, 'pinned-two', pinned: true),
            _win('@1', 1, 'one', active: true),
          ],
          serverId: 'srv-2',
          connectionEpoch: 2,
          orderRevision: 5,
          stateRevision: 6,
        );

      // Delayed legacy one-shot response (epoch 1, no serverId/revisions) must
      // not overwrite the upgraded daemon's order, pins, or revisions.
      final staleLegacyList = controller.applyConfirmedWindowList([
        _win('@1', 0, 'one', active: true),
        _win('@2', 1, 'two'),
      ], connectionEpoch: 1);
      expect(staleLegacyList.accepted, isFalse);
      expect(staleLegacyList.changed, isFalse);
      expect(_ids(controller.displayedWindows), ['@2', '@1']);
      expect(_pins(controller.displayedWindows), [true, false]);
      expect(controller.confirmedOrderRevision, 5);
      expect(controller.confirmedStateRevision, 6);

      final staleLegacySnapshot = controller.applyWindowSnapshot(
        _win('@1', 0, 'one', active: true, paneTitle: 'stale-legacy'),
        connectionEpoch: 1,
      );
      expect(staleLegacySnapshot.accepted, isFalse);
      expect(controller.displayedWindows![1].paneTitle, isNull);

      expect(controller.acceptServerIncarnation(connectionEpoch: 1), isFalse);

      // A strictly newer unversioned epoch (e.g. downgrade to an older helper)
      // retires the previous daemon and resets revision tracking.
      final downgraded = controller.applyConfirmedWindowList([
        _win('@1', 0, 'downgraded', active: true),
      ], connectionEpoch: 3);
      expect(downgraded.accepted, isTrue);
      expect(controller.activeServerId, isNull);
      expect(controller.confirmedOrderRevision, isNull);
      expect(controller.displayedWindows!.single.name, 'downgraded');

      // Retired srv-2 and older epochs stay rejected after the transition.
      expect(
        controller
            .applyConfirmedWindowList(
              [_win('@1', 0, 'late-srv-2', active: true)],
              serverId: 'srv-2',
              connectionEpoch: 3,
              orderRevision: 99,
            )
            .accepted,
        isFalse,
      );
      expect(
        controller.applyConfirmedWindowList([
          _win('@1', 0, 'older-legacy', active: true),
        ], connectionEpoch: 1).accepted,
        isFalse,
      );
    });

    test('advances epoch watermark for accepted unversioned connections and rejects older unversioned frames', () {
      final controller = MonkeyMuxWindowLayoutController();

      // Accept an unversioned epoch-5 snapshot when no versioned daemon was
      // ever active.
      final epoch5 = controller.applyConfirmedWindowList([
        _win('@1', 0, 'epoch-5', active: true),
        _win('@2', 1, 'two'),
      ], connectionEpoch: 5);
      expect(epoch5.accepted, isTrue);
      expect(controller.activeServerId, isNull);
      expect(controller.displayedWindows!.first.name, 'epoch-5');

      // A delayed epoch-4 unversioned response must be rejected rather than
      // overwriting the newer epoch-5 snapshot.
      final staleEpoch4 = controller.applyConfirmedWindowList([
        _win('@1', 0, 'stale-epoch-4', active: true),
      ], connectionEpoch: 4);
      expect(staleEpoch4.accepted, isFalse);
      expect(staleEpoch4.changed, isFalse);
      expect(controller.displayedWindows!.length, 2);
      expect(controller.displayedWindows!.first.name, 'epoch-5');
      expect(
        controller
            .applyWindowSnapshot(
              _win('@1', 0, 'stale-epoch-4', active: true, paneTitle: 'old'),
              connectionEpoch: 4,
            )
            .accepted,
        isFalse,
      );
      expect(controller.acceptServerIncarnation(connectionEpoch: 4), isFalse);

      // Same-epoch frames remain accepted.
      final sameEpochUpdate = controller.applyWindowSnapshot(
        _win('@1', 0, 'epoch-5', active: true, paneTitle: 'fresh'),
        connectionEpoch: 5,
      );
      expect(sameEpochUpdate.accepted, isTrue);
      expect(controller.displayedWindows!.first.paneTitle, 'fresh');

      // A strictly newer unversioned epoch advances the watermark further.
      final epoch6 = controller.applyConfirmedWindowList([
        _win('@1', 0, 'epoch-6', active: true),
      ], connectionEpoch: 6);
      expect(epoch6.accepted, isTrue);
      expect(controller.displayedWindows!.single.name, 'epoch-6');
      expect(controller.acceptServerIncarnation(connectionEpoch: 5), isFalse);
    });

    test('rejects lower stateRevision frames at the same orderRevision', () {
      final controller = MonkeyMuxWindowLayoutController()
        ..applyConfirmedWindowList(
          [_win('@1', 0, 'one'), _win('@2', 1, 'two', active: true)],
          serverId: 'srv-a',
          connectionEpoch: 1,
          orderRevision: 3,
          stateRevision: 8,
        );

      final staleList = controller.applyConfirmedWindowList(
        [_win('@1', 0, 'one', active: true), _win('@2', 1, 'two')],
        serverId: 'srv-a',
        connectionEpoch: 1,
        orderRevision: 3,
        stateRevision: 7,
      );
      expect(staleList.accepted, isFalse);
      expect(
        controller.displayedWindows!.firstWhere((w) => w.isActive).id,
        '@2',
      );

      final staleSnap = controller.applyWindowSnapshot(
        _win('@2', 1, 'two', active: true, paneTitle: 'stale-title'),
        serverId: 'srv-a',
        connectionEpoch: 1,
        orderRevision: 3,
        stateRevision: 7,
      );
      expect(staleSnap.accepted, isFalse);
    });
  });

  group('MuxPartitionReorderCoordinator drag identity safety', () {
    test('cancels drop when another client swaps items mid-drag keeping length identical', () {
      final coordinator = MuxPartitionReorderCoordinator();
      final start = [
        _win('@1', 0, 'A', active: true),
        _win('@2', 1, 'B'),
        _win('@3', 2, 'C'),
      ];
      coordinator.onReorderStart(start, isPinned: false, index: 1);

      // Another device swaps A and B before the drop animation commits.
      final swapped = [
        _win('@2', 0, 'B'),
        _win('@1', 1, 'A', active: true),
        _win('@3', 2, 'C'),
      ];
      final drop = coordinator.resolveDrop(
        swapped,
        isPinned: false,
        oldIndex: 1,
        newIndex: 0,
      );
      expect(drop.shouldApply, isFalse);
      expect(drop.partitionChanged, isTrue);
      expect(drop.anchorVanished, isFalse);
      expect(drop.windowId, isNull);
    });

    test(
      'flags anchorVanished when intended drop destination closes mid-drag',
      () {
        final coordinator = MuxPartitionReorderCoordinator();
        final start = [
          _win('@1', 0, 'A', active: true),
          _win('@2', 1, 'B'),
          _win('@3', 2, 'C'),
        ];
        coordinator.onReorderStart(start, isPinned: false, index: 2);

        // Destination @1 closes before drop at index 0.
        final afterClose = [
          _win('@2', 0, 'B', active: true),
          _win('@3', 1, 'C'),
        ];
        final drop = coordinator.resolveDrop(
          afterClose,
          isPinned: false,
          oldIndex: 2,
          newIndex: 0,
        );
        expect(drop.shouldApply, isFalse);
        expect(drop.anchorVanished, isTrue);
        expect(drop.partitionChanged, isTrue);
      },
    );
  });

  group('MonkeyMuxService wire protocol & demo support', () {
    test('advertises window-layout-v1 capability, serializes pin/move RPCs, and maps errors', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91001);
      final stdout = StreamController<Uint8List>();
      final control = MockSSHSession();
      final stdin = _MockStreamSink();
      final requests = <Map<String, Object?>>[];

      when(() => control.stdout).thenAnswer((_) => stdout.stream);
      when(() => control.stderr).thenAnswer((_) => const Stream.empty());
      when(() => control.done).thenAnswer((_) => Completer<void>().future);
      when(() => control.stdin).thenReturn(stdin);
      when(stdin.close).thenAnswer((_) async {});
      when(control.close).thenAnswer((_) {});
      when(() => control.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final line = utf8.decode(bytes).trim();
        requests.add(jsonDecode(line) as Map<String, Object?>);
      });
      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) async => _fakeInstallation);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => control);

      void sendFrame(Map<String, Object?> frame) {
        stdout.add(Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')));
      }

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );
      final support = service.windowLayoutSupportListenable(session, 'work')!;
      expect(support.value, isFalse);

      final emitted = <TmuxWindowChangeEvent>[];
      final sub = service
          .watchWindowChanges(session, 'work')
          .listen(emitted.add);
      await pumpEventQueue();

      // Server says hello with window-layout-v1 + initial window list.
      sendFrame({
        'type': 'hello',
        'version': '0.1.295',
        'orderRevision': 1,
        'capabilities': ['control-json-v1', 'window-layout-v1'],
      });
      sendFrame({
        'type': 'window_list',
        'status': 'ok',
        'orderRevision': 1,
        'windows': [
          _wireWin('@1', 0, 'one', active: true),
          _wireWin('@2', 1, 'two'),
          _wireWin('@3', 2, 'three'),
        ],
      });
      await pumpEventQueue();
      expect(support.value, isTrue);
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), [
        '@1',
        '@2',
        '@3',
      ]);

      // Enqueue two rapid layout ops: pin @3, then move @1 to end (null).
      final pinFuture = service.pinWindow(
        session,
        'work',
        windowId: '@3',
        pinned: true,
      );
      final moveFuture = service.moveWindow(
        session,
        'work',
        windowId: '@1',
        expectedPinned: false,
        beforeWindowId: null,
      );
      await pumpEventQueue();

      // Optimistic projection already shows [@3(p), @2, @1].
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), [
        '@3',
        '@2',
        '@1',
      ]);
      expect(_pins((emitted.last as TmuxWindowListEvent).windows), [
        true,
        false,
        false,
      ]);

      // Only the first RPC is in flight (serialized!).
      expect(requests, hasLength(1));
      expect(requests.single['type'], 'pin_window');
      expect(requests.single['windowId'], '@3');
      expect(requests.single['pinned'], isTrue);
      final pinId = requests.single['id']! as String;

      // Server broadcasts window_list with appliedRequestId then ACK.
      final pinnedList = [
        _wireWin('@3', 0, 'three', pinned: true),
        _wireWin('@1', 1, 'one', active: true),
        _wireWin('@2', 2, 'two'),
      ];
      sendFrame({
        'type': 'window_list',
        'orderRevision': 2,
        'appliedRequestId': pinId,
        'windows': pinnedList,
      });
      sendFrame({
        'id': pinId,
        'type': 'window_pinned',
        'status': 'ok',
        'orderRevision': 2,
        'windows': pinnedList,
      });
      await pinFuture;
      await pumpEventQueue();

      // Now second RPC fires with explicit `"beforeWindowId": null`.
      expect(requests, hasLength(2));
      expect(requests[1]['type'], 'move_window');
      expect(requests[1]['windowId'], '@1');
      expect(requests[1]['pinned'], isFalse);
      expect(requests[1].containsKey('beforeWindowId'), isTrue);
      expect(requests[1]['beforeWindowId'], isNull);
      final moveId = requests[1]['id']! as String;

      // Server rejects move with missing destination -> mapped cleanly and rolled back.
      sendFrame({
        'id': moveId,
        'type': 'error',
        'status': 'error',
        'error': 'destination window "@2" not found',
      });
      await expectLater(
        moveFuture,
        throwsA(
          isA<MonkeyMuxWindowLayoutException>().having(
            (e) => e.message,
            'message',
            'Destination window closed.',
          ),
        ),
      );
      await pumpEventQueue();
      // Rolled back to confirmed rev 2: [@3(p), @1, @2].
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), [
        '@3',
        '@1',
        '@2',
      ]);

      await sub.cancel();
      await stdout.close();
      await service.clearCache(session.connectionId);
    });

    test('App Review demo session supports pin and move', () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final sshService = SshService(
        hostRepository: HostRepository(
          database,
          SecretEncryptionService.forTesting(),
        ),
      );
      addTearDown(() async {
        await sshService.disconnectAll();
        await database.close();
      });
      final hostId = await database
          .into(database.hosts)
          .insert(
            HostsCompanion.insert(
              label:
                  '${AppReviewDemoService.demoHostLabelPrefix} Window layout',
              hostname: '127.0.0.1',
              port: const Value(2201),
              username: 'reviewer',
              tags: const Value('app-review,demo,monkeymux'),
            ),
          );
      final connected = await sshService.connectToHost(hostId);
      final demoSession = sshService.getSession(connected.connectionId!)!;

      final installer = _MockMonkeyMuxInstaller();
      final service = MonkeyMuxService(installer: installer);

      final support = service.windowLayoutSupportListenable(
        demoSession,
        'demo',
      )!;
      expect(support.value, isTrue);

      final initial = await service.listWindows(demoSession, 'demo');
      expect(initial.length, greaterThanOrEqualTo(3));
      final activeId = initial.firstWhere((w) => w.isActive).id!;
      final thirdId = initial[2].id!;

      await service.pinWindow(
        demoSession,
        'demo',
        windowId: thirdId,
        pinned: true,
      );
      final afterPin = await service.listWindows(demoSession, 'demo');
      expect(afterPin.first.id, thirdId);
      expect(afterPin.first.isPinned, isTrue);
      // Active window identity preserved across pin.
      expect(afterPin.firstWhere((w) => w.isActive).id, activeId);

      // Move last unpinned before first unpinned.
      final unpinned = afterPin.where((w) => !w.isPinned).toList();
      await service.moveWindow(
        demoSession,
        'demo',
        windowId: unpinned.last.id!,
        expectedPinned: false,
        beforeWindowId: unpinned.first.id,
      );
      final afterMove = await service.listWindows(demoSession, 'demo');
      expect(afterMove.first.id, thirdId);
      expect(afterMove[1].id, unpinned.last.id);

      await service.clearCache(demoSession.connectionId);
    });

    test('one-shot listWindows replaces cached windows after watcher disposal and daemon restart', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91002);
      var execCount = 0;

      final watcherStdout = StreamController<Uint8List>();
      final watcherControl = MockSSHSession();
      final watcherStdin = _MockStreamSink();
      when(() => watcherControl.stdout).thenAnswer((_) => watcherStdout.stream);
      when(() => watcherControl.stderr).thenAnswer((_) => const Stream.empty());
      when(() => watcherControl.done)
          .thenAnswer((_) => Completer<void>().future);
      when(() => watcherControl.stdin).thenReturn(watcherStdin);
      when(watcherStdin.close).thenAnswer((_) async {});
      when(watcherControl.close).thenAnswer((_) {});
      when(() => watcherControl.write(any())).thenReturn(null);

      final oneShotStdout = StreamController<Uint8List>();
      final oneShotControl = MockSSHSession();
      final oneShotStdin = _MockStreamSink();
      when(() => oneShotControl.stdout).thenAnswer((_) => oneShotStdout.stream);
      when(() => oneShotControl.stderr).thenAnswer((_) => const Stream.empty());
      when(() => oneShotControl.done)
          .thenAnswer((_) => Completer<void>().future);
      when(() => oneShotControl.stdin).thenReturn(oneShotStdin);
      when(oneShotStdin.close).thenAnswer((_) async {});
      when(oneShotControl.close).thenAnswer((_) {});
      when(() => oneShotControl.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final req =
            jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
        final id = req['id']! as String;
        oneShotStdout.add(
          Uint8List.fromList(
            utf8.encode(
              '${jsonEncode({
                'type': 'hello',
                'version': '0.1.295',
                'serverId': 'srv-new',
                'orderRevision': 1,
                'stateRevision': 1,
                'capabilities': ['control-json-v1', 'window-layout-v1'],
              })}\n'
              '${jsonEncode({
                'id': id,
                'type': 'window_list',
                'status': 'ok',
                'serverId': 'srv-new',
                'orderRevision': 1,
                'stateRevision': 2,
                'windows': [_wireWin('@1', 0, 'fresh-daemon', active: true)],
              })}\n',
            ),
          ),
        );
      });

      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) async => _fakeInstallation);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            execCount += 1;
            return execCount == 1 ? watcherControl : oneShotControl;
          });

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );
      final sub = service.watchWindowChanges(session, 'work').listen((_) {});
      await pumpEventQueue();

      watcherStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'hello',
              'version': '0.1.295',
              'serverId': 'srv-old',
              'orderRevision': 20,
              'stateRevision': 35,
              'capabilities': ['control-json-v1', 'window-layout-v1'],
            })}\n'
            '${jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'serverId': 'srv-old',
              'orderRevision': 20,
              'stateRevision': 35,
              'windows': [_wireWin('@1', 0, 'old-daemon', active: true)],
            })}\n',
          ),
        ),
      );
      await pumpEventQueue();

      // Cancel watcher, then simulate daemon replacement and one-shot query.
      await sub.cancel();
      await pumpEventQueue();

      final listed = await service.listWindows(session, 'work');
      expect(listed.single.name, 'fresh-daemon');

      await watcherStdout.close();
      await oneShotStdout.close();
      await service.clearCache(session.connectionId);
    });

    test('reconciles solicited list_windows before same-chunk active_window_changed', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91003);
      final stdout = StreamController<Uint8List>();
      final control = MockSSHSession();
      final stdin = _MockStreamSink();

      when(() => control.stdout).thenAnswer((_) => stdout.stream);
      when(() => control.stderr).thenAnswer((_) => const Stream.empty());
      when(() => control.done).thenAnswer((_) => Completer<void>().future);
      when(() => control.stdin).thenReturn(stdin);
      when(stdin.close).thenAnswer((_) async {});
      when(control.close).thenAnswer((_) {});
      when(() => control.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final req =
            jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
        if (req['type'] == 'list_windows') {
          final id = req['id']! as String;
          // Deliver the solicited list reply (@1 active) and a newer
          // active_window_changed (@2 active) in the SAME SSH chunk at the
          // same orderRevision.
          stdout.add(
            Uint8List.fromList(
              utf8.encode(
                '${jsonEncode({
                  'id': id,
                  'type': 'window_list',
                  'status': 'ok',
                  'serverId': 'srv-race',
                  'orderRevision': 2,
                  'stateRevision': 4,
                  'windows': [_wireWin('@1', 0, 'one', active: true), _wireWin('@2', 1, 'two')],
                })}\n'
                '${jsonEncode({
                  'type': 'active_window_changed',
                  'status': 'ok',
                  'serverId': 'srv-race',
                  'orderRevision': 2,
                  'stateRevision': 5,
                  'windows': [_wireWin('@1', 0, 'one'), _wireWin('@2', 1, 'two', active: true)],
                })}\n',
              ),
            ),
          );
        }
      });
      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) async => _fakeInstallation);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => control);

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );
      final emitted = <TmuxWindowChangeEvent>[];
      final sub = service
          .watchWindowChanges(session, 'work')
          .listen(emitted.add);
      await pumpEventQueue();

      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'hello',
              'version': '0.1.295',
              'serverId': 'srv-race',
              'orderRevision': 2,
              'stateRevision': 4,
              'capabilities': ['control-json-v1', 'window-layout-v1'],
            })}\n',
          ),
        ),
      );
      await pumpEventQueue();

      final listed = await service.listWindows(session, 'work');
      expect(listed.firstWhere((w) => w.isActive).id, '@2');

      // A subsequent optimistic pin must project from @2 active, never @1.
      final pinFuture = service.pinWindow(
        session,
        'work',
        windowId: '@2',
        pinned: true,
      );
      await pumpEventQueue();
      final projected = (emitted.last as TmuxWindowListEvent).windows;
      expect(projected.firstWhere((w) => w.isActive).id, '@2');

      // Attach error expectation before cancelling the observer, which fails
      // the in-flight pin RPC immediately.
      final pinError = expectLater(
        pinFuture,
        throwsA(isA<MonkeyMuxWindowLayoutException>()),
      );
      await sub.cancel();
      await stdout.close();
      await service.clearCache(session.connectionId);
      await pinError;
    });

    test('snapshot recovery publishes corrected window lists including empty lists when overtaking delayed broadcasts', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91004);
      final stdout = StreamController<Uint8List>();
      final control = MockSSHSession();
      final stdin = _MockStreamSink();
      final pendingListRequests = <String>[];

      when(() => control.stdout).thenAnswer((_) => stdout.stream);
      when(() => control.stderr).thenAnswer((_) => const Stream.empty());
      when(() => control.done).thenAnswer((_) => Completer<void>().future);
      when(() => control.stdin).thenReturn(stdin);
      when(stdin.close).thenAnswer((_) async {});
      when(control.close).thenAnswer((_) {});
      when(() => control.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final req =
            jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
        if (req['type'] == 'list_windows') {
          pendingListRequests.add(req['id']! as String);
        }
      });
      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) async => _fakeInstallation);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => control);

      void sendFrame(Map<String, Object?> frame) {
        stdout.add(Uint8List.fromList(utf8.encode('${jsonEncode(frame)}\n')));
      }

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );
      final emitted = <TmuxWindowChangeEvent>[];
      final sub = service
          .watchWindowChanges(session, 'work')
          .listen(emitted.add);
      await pumpEventQueue();

      sendFrame({
        'type': 'hello',
        'version': '0.1.295',
        'serverId': 'srv-rec',
        'orderRevision': 1,
        'stateRevision': 1,
        'capabilities': ['control-json-v1', 'window-layout-v1'],
      });
      sendFrame({
        'type': 'window_list',
        'status': 'ok',
        'serverId': 'srv-rec',
        'orderRevision': 1,
        'stateRevision': 1,
        'windows': [_wireWin('@1', 0, 'one', active: true)],
      });
      await pumpEventQueue();
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), ['@1']);

      // Single-row update for an unknown window triggers snapshot recovery.
      sendFrame({
        'type': 'window_updated',
        'serverId': 'srv-rec',
        'orderRevision': 2,
        'stateRevision': 2,
        'window': _wireWin('@2', 1, 'two'),
      });
      await pumpEventQueue();
      expect(pendingListRequests, hasLength(1));

      // Recovery response overtakes the delayed rev-2 creation broadcast.
      sendFrame({
        'id': pendingListRequests.removeAt(0),
        'type': 'window_list',
        'status': 'ok',
        'serverId': 'srv-rec',
        'orderRevision': 3,
        'stateRevision': 3,
        'windows': [
          _wireWin('@1', 0, 'one', active: true),
          _wireWin('@2', 1, 'two'),
        ],
      });
      await pumpEventQueue();

      expect(emitted.last, isA<TmuxWindowListEvent>());
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), ['@1', '@2']);

      // Delayed rev-2 broadcast is rejected and leaves subscribers on [@1, @2].
      final eventCountBeforeStale = emitted.length;
      sendFrame({
        'type': 'window_list',
        'status': 'ok',
        'serverId': 'srv-rec',
        'orderRevision': 2,
        'stateRevision': 2,
        'windows': [_wireWin('@1', 0, 'one', active: true)],
      });
      await pumpEventQueue();
      expect(emitted.length, eventCountBeforeStale);

      // Snapshot recovery returning an authoritative empty list also publishes.
      sendFrame({
        'type': 'window_updated',
        'serverId': 'srv-rec',
        'orderRevision': 4,
        'stateRevision': 4,
        'window': _wireWin('@3', 2, 'gone'),
      });
      await pumpEventQueue();
      expect(pendingListRequests, hasLength(1));

      sendFrame({
        'id': pendingListRequests.removeAt(0),
        'type': 'window_list',
        'status': 'ok',
        'serverId': 'srv-rec',
        'orderRevision': 4,
        'stateRevision': 4,
        'windows': const <Map<String, Object?>>[],
      });
      await pumpEventQueue();

      expect(emitted.last, isA<TmuxWindowListEvent>());
      expect((emitted.last as TmuxWindowListEvent).windows, isEmpty);

      await sub.cancel();
      await stdout.close();
      await service.clearCache(session.connectionId);
    });

    test('delayed unversioned one-shot response from older epoch does not overwrite upgraded watcher state', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91005);
      var execCount = 0;

      final oneShotStdout = StreamController<Uint8List>();
      final oneShotControl = MockSSHSession();
      final oneShotStdin = _MockStreamSink();
      String? oneShotRequestId;
      when(() => oneShotControl.stdout).thenAnswer((_) => oneShotStdout.stream);
      when(() => oneShotControl.stderr).thenAnswer((_) => const Stream.empty());
      when(() => oneShotControl.done)
          .thenAnswer((_) => Completer<void>().future);
      when(() => oneShotControl.stdin).thenReturn(oneShotStdin);
      when(oneShotStdin.close).thenAnswer((_) async {});
      when(oneShotControl.close).thenAnswer((_) {});
      when(() => oneShotControl.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final req =
            jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
        oneShotRequestId = req['id'] as String?;
      });

      final watcherStdout = StreamController<Uint8List>();
      final watcherControl = MockSSHSession();
      final watcherStdin = _MockStreamSink();
      when(() => watcherControl.stdout).thenAnswer((_) => watcherStdout.stream);
      when(() => watcherControl.stderr).thenAnswer((_) => const Stream.empty());
      when(() => watcherControl.done)
          .thenAnswer((_) => Completer<void>().future);
      when(() => watcherControl.stdin).thenReturn(watcherStdin);
      when(watcherStdin.close).thenAnswer((_) async {});
      when(watcherControl.close).thenAnswer((_) {});
      when(() => watcherControl.write(any())).thenReturn(null);

      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) async => _fakeInstallation);
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            execCount += 1;
            return execCount == 1 ? oneShotControl : watcherControl;
          });

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );

      // Start an unversioned one-shot listWindows (epoch 1) before the watcher.
      final legacyListFuture = service.listWindows(session, 'work');
      await pumpEventQueue();
      expect(oneShotRequestId, isNotNull);

      // Now open the watcher (epoch 2) against an upgraded daemon.
      final emitted = <TmuxWindowChangeEvent>[];
      final sub = service
          .watchWindowChanges(session, 'work')
          .listen(emitted.add);
      await pumpEventQueue();

      watcherStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'hello',
              'version': '0.1.295',
              'serverId': 'srv-upgraded',
              'orderRevision': 4,
              'stateRevision': 4,
              'capabilities': ['control-json-v1', 'window-layout-v1'],
            })}\n'
            '${jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'serverId': 'srv-upgraded',
              'orderRevision': 4,
              'stateRevision': 4,
              'windows': [_wireWin('@2', 0, 'two', pinned: true), _wireWin('@1', 1, 'one', active: true)],
            })}\n',
          ),
        ),
      );
      await pumpEventQueue();

      final layoutSupported = service.windowLayoutSupportListenable(
        session,
        'work',
      )!;
      expect(layoutSupported.value, isTrue);
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), ['@2', '@1']);
      expect(_pins((emitted.last as TmuxWindowListEvent).windows), [
        true,
        false,
      ]);
      final eventCountBeforeLegacy = emitted.length;

      // Delayed legacy one-shot response arrives without serverId or revisions.
      oneShotStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'hello',
              'version': '0.1.290',
              'capabilities': ['control-json-v1'],
            })}\n'
            '${jsonEncode({
              'id': oneShotRequestId,
              'type': 'window_list',
              'status': 'ok',
              'windows': [_wireWin('@1', 0, 'one', active: true), _wireWin('@2', 1, 'two')],
            })}\n',
          ),
        ),
      );
      final legacyResult = await legacyListFuture;
      await pumpEventQueue();

      // Upgraded daemon order, pin states, and capability support stay intact.
      expect(_ids(legacyResult), ['@2', '@1']);
      expect(_pins(legacyResult), [true, false]);
      expect(emitted.length, eventCountBeforeLegacy);
      expect(layoutSupported.value, isTrue);

      await sub.cancel();
      await oneShotStdout.close();
      await watcherStdout.close();
      await service.clearCache(session.connectionId);
    });

    test('one-shot waiting on ensureInstalled delegates to newly started unversioned watcher', () async {
      final client = MockSshClient();
      final installer = _MockMonkeyMuxInstaller();
      final session = _buildSession(client, connectionId: 91006);

      final oneShotInstallCompleter = Completer<MonkeyMuxInstallation>();
      var installCallCount = 0;
      when(
        () => installer.ensureInstalled(
          session,
          priority: any(named: 'priority'),
        ),
      ).thenAnswer((_) {
        installCallCount += 1;
        if (installCallCount == 1) {
          return oneShotInstallCompleter.future;
        }
        return Future<MonkeyMuxInstallation>.value(_fakeInstallation);
      });

      final watcherStdout = StreamController<Uint8List>();
      final watcherControl = MockSSHSession();
      final watcherStdin = _MockStreamSink();
      String? delegatedRequestId;
      when(() => watcherControl.stdout).thenAnswer((_) => watcherStdout.stream);
      when(() => watcherControl.stderr).thenAnswer((_) => const Stream.empty());
      when(() => watcherControl.done)
          .thenAnswer((_) => Completer<void>().future);
      when(() => watcherControl.stdin).thenReturn(watcherStdin);
      when(watcherStdin.close).thenAnswer((_) async {});
      when(watcherControl.close).thenAnswer((_) {});
      when(() => watcherControl.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        final req =
            jsonDecode(utf8.decode(bytes).trim()) as Map<String, Object?>;
        if (req['type'] == 'list_windows') {
          delegatedRequestId = req['id'] as String?;
        }
      });

      var execCount = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            execCount += 1;
            return watcherControl;
          });

      final service = MonkeyMuxService(
        installer: installer,
        agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
      );

      // Start listWindows before any watcher exists; it pauses on ensureInstalled.
      final listFuture = service.listWindows(session, 'work');
      await pumpEventQueue();
      expect(execCount, 0);

      // Start the watcher against an unversioned daemon while listWindows is
      // still awaiting ensureInstalled.
      final emitted = <TmuxWindowChangeEvent>[];
      final sub = service
          .watchWindowChanges(session, 'work')
          .listen(emitted.add);
      await pumpEventQueue();
      expect(execCount, 1);

      watcherStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'hello',
              'version': '0.1.290',
              'capabilities': ['control-json-v1'],
            })}\n'
            '${jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'windows': [_wireWin('@1', 0, 'one', active: true)],
            })}\n',
          ),
        ),
      );
      await pumpEventQueue();
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), ['@1']);

      // Unblock the earlier listWindows call: it must delegate to the active
      // watcher rather than opening a second one-shot exec with a higher epoch.
      oneShotInstallCompleter.complete(_fakeInstallation);
      await pumpEventQueue();
      expect(execCount, 1);
      expect(delegatedRequestId, isNotNull);

      watcherStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'id': delegatedRequestId,
              'type': 'window_list',
              'status': 'ok',
              'windows': [_wireWin('@1', 0, 'one', active: true), _wireWin('@2', 1, 'two')],
            })}\n',
          ),
        ),
      );
      final listed = await listFuture;
      await pumpEventQueue();
      expect(_ids(listed), ['@1', '@2']);

      // Subsequent events on the live unversioned watcher must remain accepted.
      watcherStdout.add(
        Uint8List.fromList(
          utf8.encode(
            '${jsonEncode({
              'type': 'window_list',
              'status': 'ok',
              'windows': [_wireWin('@1', 0, 'one'), _wireWin('@2', 1, 'two', active: true), _wireWin('@3', 2, 'three')],
            })}\n',
          ),
        ),
      );
      await pumpEventQueue();
      expect(_ids((emitted.last as TmuxWindowListEvent).windows), [
        '@1',
        '@2',
        '@3',
      ]);

      await sub.cancel();
      await watcherStdout.close();
      await service.clearCache(session.connectionId);
    });
  });

  group('terminal_screen_policy window identity helpers', () {
    test('pending selection key follows window across index changes', () {
      final before = [_win('@1', 0, 'one', active: true), _win('@2', 1, 'two')];
      final reordered = [
        _win('@2', 0, 'two', pinned: true),
        _win('@1', 1, 'one', active: true),
      ];

      final displayedBefore = resolveTmuxBarDisplayedWindows(
        before,
        pendingSelectedWindowKey: '@2',
      )!;
      expect(displayedBefore.firstWhere((w) => w.isActive).id, '@2');

      // Even after @2 moves to index 0, pending selection still tracks @2.
      final displayedAfter = resolveTmuxBarDisplayedWindows(
        reordered,
        pendingSelectedWindowKey: '@2',
      )!;
      expect(displayedAfter.firstWhere((w) => w.isActive).id, '@2');
      expect(
        resolveTmuxBarPendingSelectedWindowKey(
          reordered,
          pendingSelectedWindowKey: '@2',
        ),
        '@2',
      );
      // Once server confirms @2 is active, pending key clears.
      expect(
        resolveTmuxBarPendingSelectedWindowKey([
          _win('@2', 0, 'two', active: true, pinned: true),
          _win('@1', 1, 'one'),
        ], pendingSelectedWindowKey: '@2'),
        isNull,
      );
    });

    test(
      'reordering windows with stable IDs does not trigger theme refresh',
      () {
        final before = [
          _win('@1', 0, 'one', active: true),
          _win('@2', 1, 'two'),
        ];
        final reordered = [
          _win('@2', 0, 'two', pinned: true),
          _win('@1', 1, 'one', active: true),
        ];

        expect(
          shouldRefreshTmuxThemeAfterWindowChange(before, reordered),
          isFalse,
        );
      },
    );

    test('resolveTerminalScreenCanPop blocks Back while mux bar is arranging even if pinned', () {
      expect(
        resolveTerminalScreenCanPop(
          isTmuxBarExpanded: false,
          isTmuxBarArranging: true,
        ),
        isFalse,
      );
      expect(
        resolveTerminalScreenCanPop(
          isTmuxBarExpanded: true,
          isTmuxBarArranging: true,
        ),
        isFalse,
      );
      expect(resolveTerminalScreenCanPop(isTmuxBarExpanded: false), isTrue);
    });

    test('ConnectionWindowEntry.identity tracks stable window key across remote reorders', () {
      final before = buildConnectionWindowEntries(
        windows: [_win('@1', 0, 'one', active: true), _win('@2', 1, 'two')],
        sessions: const [],
      );
      final after = buildConnectionWindowEntries(
        windows: [
          _win('@2', 0, 'two', pinned: true),
          _win('@1', 1, 'one', active: true),
        ],
        sessions: const [],
      );

      final twoBefore = before.firstWhere((e) => e.window?.id == '@2');
      final twoAfter = after.firstWhere((e) => e.window?.id == '@2');
      expect(twoBefore.identity, 'window:@2');
      expect(twoAfter.identity, twoBefore.identity);
    });
  });
}
