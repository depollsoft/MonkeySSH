import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_notification_target.dart';
import 'package:monkeyssh/domain/services/push/push_event.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mocks.dart';

void registerAcpNotificationTargetTests() {
  group('acp_notification_target', () {
    final target = AcpSessionKey.of(
      hostId: 7,
      providerId: 'builtin:pi',
      bridgeId: 'bridge-1',
      acpSessionId: 'session-1',
    );
    SshSession connection(int id, {int hostId = 7}) =>
        SshSession(
            client: MockSshClient(),
            connectionId: id,
            hostId: hostId,
            config: const SshConnectionConfig(
              hostname: 'example.com',
              port: 22,
              username: 'test',
            ),
          )
          ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
          ..remoteMuxSessionName = 'workspace-$id';
    final window = TmuxWindow(
      index: 2,
      id: '@3',
      name: 'Pi',
      isActive: false,
      nativeAcpBridgeId: target.bridgeId,
      nativeAcpProviderId: target.providerId,
    );

    test('finds the connection of a chat restarted on a new bridge', () async {
      final restarted = TmuxWindow(
        index: 2,
        id: '@9',
        name: 'Pi',
        isActive: false,
        nativeAcpBridgeId: 'bridge-2',
        nativeAcpPreviousBridgeIds: [target.bridgeId],
        nativeAcpProviderId: target.providerId,
      );
      Future<List<TmuxWindow>> listWindows(
        SshSession session,
        String workspace,
      ) async => session.connectionId == 3 ? [restarted] : [];

      expect(
        await resolveAcpNotificationConnection(
          target: target,
          sessions: [connection(2), connection(3)],
          listWindows: listWindows,
        ),
        3,
      );
      expect(
        await resolveAcpBridgeConnection(
          hostId: 7,
          bridgeId: target.bridgeId,
          sessions: [connection(2), connection(3)],
          listWindows: listWindows,
        ),
        3,
      );
    });

    test(
      'finds owning connection after focus moved to another window',
      () async {
        final queried = <int>[];
        final result = await resolveAcpNotificationConnection(
          target: target,
          sessions: [connection(1, hostId: 8), connection(2), connection(3)],
          listWindows: (session, workspace) async {
            queried.add(session.connectionId);
            expect(workspace, 'workspace-${session.connectionId}');
            return session.connectionId == 3 ? [window] : [];
          },
        );
        expect(result, 3);
        expect(queried, [2, 3]);
      },
    );

    test(
      'prefers the focused connection when several share the workspace',
      () async {
        final result = await resolveAcpNotificationConnection(
          target: target,
          sessions: [
            connection(1),
            connection(2)..activeNativeAcpSessionKey = target,
          ],
          listWindows: (_, _) async => [window],
        );
        expect(result, 2);
      },
    );

    test('starts all lookups before waiting for stale connections', () async {
      final pending = <int, Completer<List<TmuxWindow>>>{};
      final result = resolveAcpNotificationConnection(
        target: target,
        sessions: [connection(1), connection(2), connection(3)],
        listWindows: (session, _) {
          final completer = Completer<List<TmuxWindow>>();
          pending[session.connectionId] = completer;
          return completer.future;
        },
      );
      expect(pending.keys, [1, 2, 3]);
      pending[3]!.complete([window]);
      pending[2]!.completeError(TimeoutException('Lookup timed out'));
      pending[1]!.completeError(TimeoutException('Lookup timed out'));
      expect(await result, 3);
    });

    test(
      'keeps focused preference when another lookup finishes first',
      () async {
        final pending = <int, Completer<List<TmuxWindow>>>{};
        final result = resolveAcpNotificationConnection(
          target: target,
          sessions: [
            connection(1),
            connection(2)..activeNativeAcpSessionKey = target,
          ],
          listWindows: (session, _) {
            final completer = Completer<List<TmuxWindow>>();
            pending[session.connectionId] = completer;
            return completer.future;
          },
        );
        expect(pending.keys, [2, 1]);
        pending[1]!.complete([window]);
        pending[2]!.complete([window]);
        expect(await result, 2);
      },
    );

    test('window membership takes precedence over stale saved focus', () async {
      final result = await resolveAcpNotificationConnection(
        target: target,
        sessions: [
          connection(1)..activeNativeAcpSessionKey = target,
          connection(2),
        ],
        listWindows: (session, _) async =>
            session.connectionId == 2 ? [window] : [],
      );
      expect(result, 2);
    });

    test('continues looking when another connection lookup fails', () async {
      final result = await resolveAcpNotificationConnection(
        target: target,
        sessions: [connection(1), connection(2)],
        listWindows: (session, _) async {
          if (session.connectionId == 1) throw StateError('Disconnected');
          return [window];
        },
      );
      expect(result, 2);
    });

    test('falls back to exact saved focus when window lookup fails', () async {
      final result = await resolveAcpNotificationConnection(
        target: target,
        sessions: [
          connection(1),
          connection(2)..activeNativeAcpSessionKey = target,
        ],
        listWindows: (_, _) async => throw StateError('Disconnected'),
      );
      expect(result, 2);
    });

    test('no open connections leaves the terminal free to reconnect', () async {
      expect(
        await resolveAcpNotificationConnection(
          target: target,
          sessions: [],
          listWindows: (_, _) async => fail('No open connection'),
        ),
        isNull,
      );
    });

    test(
      'does not select a window belonging to a different provider',
      () async {
        expect(
          await resolveAcpNotificationConnection(
            target: target,
            sessions: [connection(1)],
            listWindows: (_, _) async => [
              TmuxWindow(
                index: 2,
                name: 'Other',
                isActive: true,
                nativeAcpBridgeId: target.bridgeId,
                nativeAcpProviderId: 'builtin:copilot-cli',
              ),
            ],
          ),
          isNull,
        );
      },
    );

    test('resolveAcpBridgeConnection finds owning workspace and prefers matching session ref', () async {
      final forkA = AcpSessionKey.of(
        hostId: 7,
        providerId: 'builtin:antigravity-acp',
        bridgeId: '0123456789abcdef0123456789abcdef',
        acpSessionId: 'fork-a',
      );
      final forkB = AcpSessionKey.of(
        hostId: 7,
        providerId: 'builtin:antigravity-acp',
        bridgeId: '0123456789abcdef0123456789abcdef',
        acpSessionId: 'fork-b',
      );
      final bridgeWindow = TmuxWindow(
        index: 1,
        id: '@2',
        name: 'Antigravity',
        isActive: false,
        nativeAcpBridgeId: forkA.bridgeId,
        nativeAcpProviderId: forkA.providerId,
      );
      final refB = pushNativeChat(
        forkB.bridgeId,
        forkB.acpSessionId,
      )!.sessionRef;
      final result = await resolveAcpBridgeConnection(
        hostId: 7,
        bridgeId: forkB.bridgeId,
        acpSessionRef: refB,
        sessions: [
          connection(1)..activeNativeAcpSessionKey = forkA,
          connection(2)..activeNativeAcpSessionKey = forkB,
        ],
        listWindows: (_, _) async => [bridgeWindow],
      );
      expect(result, 2);
    });

    test('skips sessions that have started closing', () async {
      final closingClient = MockSshClient();
      when(closingClient.close).thenAnswer((_) async {});
      final closingSession =
          SshSession(
              client: closingClient,
              connectionId: 1,
              hostId: 7,
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'test',
              ),
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'workspace-1'
            ..activeNativeAcpSessionKey = target;
      final closeFuture = closingSession.close();

      final liveSession = connection(2);
      final queried = <int>[];
      final result = await resolveAcpNotificationConnection(
        target: target,
        sessions: [closingSession, liveSession],
        listWindows: (session, _) async {
          queried.add(session.connectionId);
          return [window];
        },
      );
      await closeFuture;

      expect(closingSession.isClosing, isTrue);
      expect(queried, [2]);
      expect(result, 2);
    });

    test(
      'resolveAcpNotificationTarget returns connection, workspace, and window',
      () async {
        final result = await resolveAcpNotificationTarget(
          target: target,
          sessions: [connection(1), connection(2)],
          listWindows: (session, workspace) async =>
              session.connectionId == 2 ? [window] : [],
        );
        expect(
          result,
          const ResolvedAcpNotificationTarget(
            connectionId: 2,
            tmuxSessionName: 'workspace-2',
            tmuxWindowIndex: 2,
            tmuxWindowId: '@3',
          ),
        );
      },
    );

    test('resolveAcpNotificationTarget falls back to saved focus workspace when lookup fails', () async {
      final result = await resolveAcpNotificationTarget(
        target: target,
        sessions: [
          connection(1),
          connection(2)..activeNativeAcpSessionKey = target,
        ],
        listWindows: (_, _) async => throw StateError('Disconnected'),
      );
      expect(
        result,
        const ResolvedAcpNotificationTarget(
          connectionId: 2,
          tmuxSessionName: 'workspace-2',
        ),
      );
    });
  });
}
