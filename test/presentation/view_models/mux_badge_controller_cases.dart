// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/mux_session_end_holds.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/view_models/mux_badge_controller.dart';

import '../../helpers/mocks.dart';

class _Mux extends Mock implements RemoteMultiplexerService {}

/// Registers tests from mux_badge_controller_test.dart.
void registerPresentationViewModelsMuxBadgeControllerTests() {
  group('MuxBadgeController', () {
    late _Mux mux;
    late MockSshSession session;
    late StreamController<TmuxWindowChangeEvent> events;
    late MuxBadgeController controller;
    late List<List<TmuxWindow>?> published;
    late RemoteMuxBackend backend;
    late int disconnected;
    setUp(() {
      mux = _Mux();
      session = MockSshSession();
      backend = RemoteMuxBackend.tmux;
      disconnected = 0;
      published = [];
      events = StreamController<TmuxWindowChangeEvent>.broadcast(sync: true);
      when(() => session.connectionId).thenReturn(7);
      when(
        () => mux.watchWindowChanges(
          session,
          'work',
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) => events.stream);
      when(
        () => mux.listWindows(
          session,
          'work',
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer(
        (_) async => const [
          TmuxWindow(index: 0, name: 'editor', isActive: true),
        ],
      );
      controller = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => backend,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => mux,
        extraFlags: () => '-L test',
        onWindowsChanged: published.add,
        disconnect: (_, _) async => disconnected++,
      );
    });
    tearDown(() async {
      if (controller.mounted) controller.dispose();
      await events.close();
    });

    test(
      'queries and events publish the current backend and session',
      () async {
        await controller.queryTmux();
        expect(controller.queried, isTrue);
        expect(controller.sessionName, 'work');
        expect(controller.muxBackend, RemoteMuxBackend.tmux);
        expect(controller.windows!.single.name, 'editor');
        events.add(
          const TmuxWindowListEvent([
            TmuxWindow(index: 1, name: 'shell', isActive: true),
          ]),
        );
        expect(controller.windows!.single.name, 'shell');
        expect(published.last, controller.windows);
        verify(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
            .called(1);
      },
    );

    test('a new badge restores the last windows of its workspace', () async {
      const work = (backend: RemoteMuxBackend.tmux, name: 'work');
      MuxBadgeController rebuilt({String extraFlags = '-L test'}) {
        final next = MuxBadgeController(
          getSession: () => session,
          resolveBackend: (_) => backend,
          resolveSessionName: (_, _) async => 'work',
          serviceForBackend: (_) => mux,
          extraFlags: () => extraFlags,
          onWindowsChanged: published.add,
          disconnect: (_, _) async {},
        );
        addTearDown(next.dispose);
        return next;
      }

      controller.restore(session, work);
      expect(controller.queried, isFalse);
      const windows = [TmuxWindow(index: 0, name: 'editor', isActive: true)];
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) async => windows);
      await controller.queryTmux();
      controller.dispose();
      published.clear();

      final other = rebuilt()
        ..restore(session, (backend: RemoteMuxBackend.tmux, name: 'other'));
      expect(other.windows, isNull);
      // The same name on another tmux server is another workspace.
      final moved = rebuilt(extraFlags: '-L other')..restore(session, work);
      expect(moved.windows, isNull);
      final next = rebuilt()..restore(session, work);
      expect(next.queried, isTrue);
      expect(next.windows, windows);
      expect(next.isRestored, isTrue);
      expect(published, isEmpty);
      // The first answer is reported even when nothing changed.
      await next.queryTmux();
      expect(published, [windows]);
      expect(next.isRestored, isFalse);

      // News of one window says nothing about the others.
      final listed = Completer<List<TmuxWindow>>();
      final started = Completer<void>();
      var calls = 0;
      const latest = [TmuxWindow(index: 0, name: 'latest', isActive: true)];
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) {
            if (++calls > 1) return Future.value(latest);
            started.complete();
            return listed.future;
          });
      final updated = rebuilt()..restore(session, work);
      final query = updated.queryTmux();
      await started.future;
      events.add(
        const TmuxWindowSnapshotEvent(
          TmuxWindow(index: 0, name: 'renamed', isActive: true),
        ),
      );
      expect(updated.windows!.single.name, 'renamed');
      expect(updated.isRestored, isTrue);
      // MonkeyMux also sends lists it derives from what it has cached.
      events.add(
        const TmuxWindowListEvent([
          TmuxWindow(index: 0, name: 'cached', isActive: true),
        ]),
      );
      expect(updated.windows!.single.name, 'cached');
      expect(updated.isRestored, isTrue);
      listed.complete(windows);
      await query;
      expect(updated.windows, windows);
      expect(updated.isRestored, isFalse);
      // The list may also have been newer than the answer, so ask once more.
      await pumpEventQueue();
      expect(updated.windows, latest);
      expect(calls, 2);

      // A list that agrees with the answer needs no second request.
      calls = 0;
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) async {
            calls++;
            events.add(const TmuxWindowListEvent(latest));
            return latest;
          });
      final agreed = rebuilt()..restore(session, work);
      await agreed.queryTmux();
      await pumpEventQueue();
      expect(agreed.windows, latest);
      expect(agreed.isRestored, isFalse);
      expect(calls, 1);

      // An ended workspace leaves nothing to restore.
      events.add(const TmuxWindowListEvent([]));
      expect((rebuilt()..restore(session, work)).windows, isNull);
    });

    test('a failed answer is retried until it confirms the windows', () async {
      const work = (backend: RemoteMuxBackend.tmux, name: 'work');
      await controller.queryTmux();
      const window = TmuxWindow(index: 0, name: 'cached', isActive: true);
      for (final event in const [
        TmuxWindowListEvent([window]),
        TmuxWindowSnapshotEvent(window),
      ]) {
        var calls = 0;
        when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
            .thenAnswer((_) async {
              if (++calls == 1) throw StateError('no channel');
              return const [window];
            });
        final next = MuxBadgeController(
          getSession: () => session,
          resolveBackend: (_) => backend,
          resolveSessionName: (_, _) async => 'work',
          serviceForBackend: (_) => mux,
          extraFlags: () => '-L test',
          onWindowsChanged: published.add,
          disconnect: (_, _) async {},
          isAppForeground: () => true,
          retryInitialDelay: const Duration(milliseconds: 10),
        )..restore(session, work);
        addTearDown(next.dispose);
        await next.queryTmux();
        // Cached news must not stand in for the answer or call it off.
        events.add(event);
        expect(next.isRestored, isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(next.isRestored, isFalse);
      }
    });

    test('tmux confirms restored windows without its cache', () async {
      const work = (backend: RemoteMuxBackend.tmux, name: 'work');
      await controller.queryTmux();
      final tmux = MockTmuxService();
      when(
        () => tmux.watchWindowChanges(session, 'work', extraFlags: '-L test'),
      ).thenAnswer((_) => events.stream);
      const cached = [TmuxWindow(index: 0, name: 'cached', isActive: true)];
      when(() => tmux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) async => cached);
      when(() => tmux.freshWindows(session, 'work', extraFlags: '-L test'))
          .thenThrow(StateError('no channel'));
      final next = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => backend,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => tmux,
        extraFlags: () => '-L test',
        onWindowsChanged: published.add,
        disconnect: (_, _) async {},
      )..restore(session, work);
      addTearDown(next.dispose);
      await next.queryTmux();
      expect(next.windows!.single.name, 'editor');
      expect(next.isRestored, isTrue);

      const fresh = [TmuxWindow(index: 0, name: 'fresh', isActive: true)];
      when(() => tmux.freshWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) async => fresh);
      await next.queryTmux();
      expect(next.windows, fresh);
      expect(next.isRestored, isFalse);
      // Later queries may use the cache again.
      await next.queryTmux();
      expect(next.windows, cached);
    });

    test('MonkeyMux confirms restored windows with a new request', () async {
      const work = (backend: RemoteMuxBackend.monkeyMux, name: 'work');
      backend = RemoteMuxBackend.monkeyMux;
      await controller.queryTmux();
      final monkeyMux = MockMonkeyMuxService();
      when(() => monkeyMux.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => events.stream);
      // This one can join a request that began before the badge was rebuilt.
      const joined = [TmuxWindow(index: 0, name: 'joined', isActive: true)];
      when(() => monkeyMux.listWindows(session, 'work'))
          .thenAnswer((_) async => joined);
      const fresh = [TmuxWindow(index: 0, name: 'fresh', isActive: true)];
      when(() => monkeyMux.refreshWindows(session, 'work'))
          .thenAnswer((_) async => fresh);
      final next = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => backend,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => monkeyMux,
        extraFlags: () => null,
        onWindowsChanged: published.add,
        disconnect: (_, _) async {},
      )..restore(session, work);
      addTearDown(next.dispose);
      expect(next.isRestored, isTrue);
      await next.queryTmux();
      expect(next.windows, fresh);
      expect(next.isRestored, isFalse);
      // Later queries may share a request again.
      await next.queryTmux();
      expect(next.windows, joined);
    });

    test(
      'an empty list ends a restored workspace only once confirmed',
      () async {
        const work = (backend: RemoteMuxBackend.monkeyMux, name: 'work');
        backend = RemoteMuxBackend.monkeyMux;
        await controller.queryTmux();
        controller.dispose();
        const live = [TmuxWindow(index: 0, name: 'live', isActive: true)];
        for (final (answers, probes) in <(List<List<TmuxWindow>?>, List<bool>)>[
          // The list came from an ended workspace that has a replacement.
          ([live], []),
          // A closed channel alone does not mean that the workspace ended.
          ([null, live], [false]),
          ([null], [true]),
        ]) {
          final ended = probes.contains(true);
          disconnected = 0;
          final started = Completer<void>();
          final heard = Completer<void>();
          final monkeyMux = MockMonkeyMuxService();
          when(() => monkeyMux.watchWindowChanges(session, 'work'))
              .thenAnswer((_) => events.stream);
          when(() => monkeyMux.refreshWindows(session, 'work'))
              .thenAnswer((_) async {
                if (!started.isCompleted) started.complete();
                await heard.future;
                final answer = answers.removeAt(0);
                return answer ??
                    (throw const MonkeyMuxInstallException(
                      'MonkeyMux control channel closed.',
                    ));
              });
          when(() => monkeyMux.isWorkspaceMissing(session, 'work'))
              .thenAnswer((_) async => probes.removeAt(0));
          when(() => monkeyMux.listWindows(session, 'work'))
              .thenAnswer((_) async => live);
          final next = MuxBadgeController(
            getSession: () => session,
            resolveBackend: (_) => backend,
            resolveSessionName: (_, _) async => 'work',
            serviceForBackend: (_) => monkeyMux,
            extraFlags: () => null,
            onWindowsChanged: published.add,
            disconnect: (_, _) async => disconnected++,
            isAppForeground: () => true,
            retryInitialDelay: const Duration(milliseconds: 10),
          )..restore(session, work);
          expect(next.isRestored, isTrue);
          final query = next.queryTmux();
          await started.future;
          events.add(const TmuxWindowListEvent([]));
          await pumpEventQueue();
          expect(disconnected, 0);
          expect(next.windows, isNotEmpty);
          heard.complete();
          await query;
          await Future<void>.delayed(const Duration(milliseconds: 60));
          expect(answers, isEmpty);
          expect(probes, isEmpty);
          expect(disconnected, ended ? 1 : 0);
          expect(next.windows, ended ? isEmpty : live);
          next.dispose();
        }
      },
    );

    test('windows of a workspace that ended unheard go away', () async {
      const work = (backend: RemoteMuxBackend.monkeyMux, name: 'work');
      backend = RemoteMuxBackend.monkeyMux;
      await controller.queryTmux();
      controller.dispose();
      published.clear();
      final monkeyMux = MockMonkeyMuxService();
      when(() => monkeyMux.watchWindowChanges(session, 'work'))
          .thenAnswer((_) => events.stream);
      when(() => monkeyMux.refreshWindows(session, 'work')).thenThrow(
        const MonkeyMuxInstallException('MonkeyMux control channel closed.'),
      );
      final probes = [false, true];
      when(() => monkeyMux.isWorkspaceMissing(session, 'work'))
          .thenAnswer((_) async => probes.removeAt(0));
      const back = [TmuxWindow(index: 0, name: 'back', isActive: true)];
      when(() => monkeyMux.listWindows(session, 'work'))
          .thenAnswer((_) async => back);
      final next = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => backend,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => monkeyMux,
        extraFlags: () => null,
        onWindowsChanged: published.add,
        disconnect: (_, _) async => disconnected++,
        isAppForeground: () => true,
        retryInitialDelay: const Duration(milliseconds: 10),
      )..restore(session, work);
      addTearDown(next.dispose);
      await next.queryTmux();
      // A lost answer says nothing about the workspace.
      expect(next.windows!.single.name, 'editor');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(probes, isEmpty);
      // The server may only be restarting, so stay connected and look again.
      expect(disconnected, 0);
      expect(published, [null, back]);
      expect(next.windows, back);
      expect(next.isRestored, isFalse);
    });

    test('cached news does not relabel the windows a host confirms', () async {
      const work = (backend: RemoteMuxBackend.tmux, name: 'work');
      await controller.queryTmux();
      controller.dispose();
      final listed = Completer<List<TmuxWindow>>();
      final started = Completer<void>();
      var calls = 0;
      const replaced = [TmuxWindow(index: 0, name: 'replaced', isActive: true)];
      const latest = [TmuxWindow(index: 0, name: 'latest', isActive: true)];
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) {
            if (++calls > 1) return Future.value(latest);
            started.complete();
            return listed.future;
          });
      final next = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => backend,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => mux,
        extraFlags: () => '-L test',
        onWindowsChanged: published.add,
        disconnect: (_, _) async {},
      )..restore(session, work);
      addTearDown(next.dispose);
      published.clear();
      final query = next.queryTmux();
      await started.future;
      // tmux describes the old window from its cache.
      events.add(
        const TmuxWindowSnapshotEvent(
          TmuxWindow(index: 0, name: 'old', isActive: true),
        ),
      );
      listed.complete(replaced);
      await query;
      await pumpEventQueue();
      // The news may also have been real, so the host is asked once more.
      expect(published.map((windows) => windows!.single.name), [
        'old',
        'replaced',
        'latest',
      ]);
      expect(next.isRestored, isFalse);
      expect(calls, 2);
    });

    test('disposal ignores an in-flight window result', () async {
      final result = Completer<List<TmuxWindow>>();
      final started = Completer<void>();
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) {
            started.complete();
            return result.future;
          });
      final query = controller.queryTmux();
      await started.future;
      controller.dispose();
      result.complete(const [
        TmuxWindow(index: 0, name: 'late', isActive: true),
      ]);
      await query;
      expect(published, isEmpty);
      expect(controller.windows, isNull);
    });

    test('a stale overlapping refresh reloads the current query', () async {
      final stale = Completer<List<TmuxWindow>>();
      final started = Completer<void>();
      var calls = 0;
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) {
            calls++;
            if (calls == 1) {
              started.complete();
              return stale.future;
            }
            return Future.value(const [
              TmuxWindow(index: 1, name: 'current', isActive: true),
            ]);
          });
      final currentPublished = Completer<void>();
      controller.addListener(() {
        if (controller.windows?.single.name == 'current' &&
            !currentPublished.isCompleted) {
          currentPublished.complete();
        }
      });
      final first = controller.queryTmux();
      await started.future;
      await controller.queryTmux();
      stale.complete(const [
        TmuxWindow(index: 0, name: 'stale', isActive: true),
      ]);
      await first;
      await currentPublished.future;
      expect(controller.windows!.single.name, 'current');
      expect(
        published.any((windows) => windows?.single.name == 'stale'),
        isFalse,
      );
      expect(calls, 2);
    });

    test('a window snapshot does not discard a structural reload', () async {
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer(
            (_) async => const [
              TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
              TmuxWindow(index: 2, name: 'two', isActive: false, id: '@2'),
            ],
          );
      await controller.queryTmux();
      expect(controller.windows, hasLength(2));

      // @2 closes; the reload is in flight when a snapshot for @1 arrives.
      final reload = Completer<List<TmuxWindow>>();
      when(() => mux.listWindows(session, 'work', extraFlags: '-L test'))
          .thenAnswer((_) => reload.future);
      events
        ..add(const TmuxWindowReloadEvent())
        ..add(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(index: 1, name: 'renamed', isActive: true, id: '@1'),
          ),
        );
      reload.complete(const [
        TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
      ]);
      await pumpEventQueue();

      expect(controller.windows!.map((w) => w.name), ['renamed']);
      expect(published.last, controller.windows);
    });

    test(
      'negative answers back off, settle, and pause in background',
      () async {
        var probes = 0;
        var foreground = true;
        controller.dispose();
        controller = MuxBadgeController(
          getSession: () => session,
          resolveBackend: (_) => backend,
          resolveSessionName: (_, _) async {
            probes++;
            return null;
          },
          serviceForBackend: (_) => mux,
          extraFlags: () => null,
          onWindowsChanged: published.add,
          disconnect: (_, _) async => disconnected++,
          isAppForeground: () => foreground,
          retryInitialDelay: const Duration(milliseconds: 2),
          retryMaxDelay: const Duration(milliseconds: 8),
        );
        foreground = false;
        await controller.queryTmux();
        expect(controller.queried, isTrue);
        expect(controller.windows, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(probes, 1, reason: 'no remote probes while backgrounded');

        foreground = true;
        // Retries at 2 ms and 4 ms; the 8 ms delay reaches the cap and settles.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(probes, 3);

        when(() => session.remoteMuxSessionName).thenReturn('work');
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(probes, 4, reason: 'a changed mux identity re-probes once');
      },
    );

    test('empty MonkeyMux results disconnect and omit tmux flags', () async {
      backend = RemoteMuxBackend.monkeyMux;
      when(() => mux.listWindows(session, 'work')).thenAnswer((_) async => []);
      await controller.queryTmux();
      expect(controller.muxBackend, RemoteMuxBackend.monkeyMux);
      expect(controller.windows, isEmpty);
      expect(controller.sessionName, 'work');
      expect(disconnected, 1);
      await controller.disconnectEndedMonkeyMuxSession(session);
      expect(disconnected, 1);
      verify(() => mux.listWindows(session, 'work')).called(1);
    });
  });

  group('MuxBadgeController session end holds', () {
    late List<int> disconnected;
    late MuxSessionEndHolds holds;
    late MuxBadgeController controller;
    late SshSession session;

    setUp(() {
      disconnected = <int>[];
      holds = MuxSessionEndHolds();
      controller = MuxBadgeController(
        getSession: () => null,
        resolveBackend: (_) => RemoteMuxBackend.monkeyMux,
        resolveSessionName: (_, _) async => null,
        serviceForBackend: (_) => throw UnimplementedError(),
        extraFlags: () => null,
        onWindowsChanged: (_) {},
        disconnect: (session, _) async =>
            disconnected.add(session.connectionId),
        sessionEndHolds: holds,
      );
      session = SshSession(
        connectionId: 7,
        hostId: 1,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'dev',
        ),
      );
    });

    tearDown(() => controller.dispose());

    test('an ended session waits for a held window close to finish', () async {
      final release = controller.holdSessionEnd(7);

      final ending = controller.disconnectEndedMonkeyMuxSession(session);
      await pumpEventQueue();
      expect(disconnected, isEmpty);

      release();
      release();
      await ending;
      expect(disconnected, [7]);
    });

    test(
      'waits for a close held elsewhere, such as the terminal above it',
      () async {
        final release = holds.hold(7);

        final ending = controller.disconnectEndedMonkeyMuxSession(session);
        await pumpEventQueue();
        expect(disconnected, isEmpty);

        release();
        await ending;
        expect(disconnected, [7]);
      },
    );

    test('waits for every overlapping close, not only the newest', () async {
      final releaseFirst = controller.holdSessionEnd(7);
      final releaseSecond = controller.holdSessionEnd(7);

      final ending = controller.disconnectEndedMonkeyMuxSession(session);
      releaseSecond();
      await pumpEventQueue();
      expect(disconnected, isEmpty);

      releaseFirst();
      await ending;
      expect(disconnected, [7]);
    });

    test('an ended workspace spares the shell that had left it', () async {
      session
        ..remoteMuxSessionName = 'work'
        ..remoteMuxSessionName = null;
      controller.keepsPlainShell = true;
      await controller.disconnectEndedMonkeyMuxSession(session);
      expect(disconnected, isEmpty);

      // It went back, so the workspace takes it along again.
      session.remoteMuxSessionName = 'work';
      await controller.disconnectEndedMonkeyMuxSession(session);
      expect(disconnected, [7]);
    });

    test('a terminal that moves on while a close holds it stays', () async {
      session
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
      controller.sessionName = 'work';
      final release = controller.holdSessionEnd(7);
      final ending = controller.disconnectEndedMonkeyMuxSession(session);
      session.remoteMuxSessionName = 'other';
      release();
      await ending;
      expect(disconnected, isEmpty);

      // It can also move before the end is handled, or during the cleanup.
      await controller.disconnectEndedMonkeyMuxSession(session);
      expect(disconnected, isEmpty);
      bool Function()? stillEnded;
      session.remoteMuxSessionName = 'work';
      final next = MuxBadgeController(
        getSession: () => session,
        resolveBackend: (_) => RemoteMuxBackend.monkeyMux,
        resolveSessionName: (_, _) async => 'work',
        serviceForBackend: (_) => throw UnimplementedError(),
        extraFlags: () => null,
        onWindowsChanged: (_) {},
        disconnect: (_, check) async => stillEnded = check,
      )..sessionName = 'work';
      addTearDown(next.dispose);
      await next.disconnectEndedMonkeyMuxSession(session);
      expect(stillEnded!(), isTrue);
      session.remoteMuxSessionName = null;
      expect(stillEnded!(), isTrue);
      session.remoteMuxSessionName = 'other';
      expect(stillEnded!(), isFalse);
    });

    test('a hold on another connection does not delay this one', () async {
      holds.hold(8);

      await controller.disconnectEndedMonkeyMuxSession(session);

      expect(disconnected, [7]);
      expect(holds.isHeld(8), isTrue);
    });
  });

  group('HostRowData value equality', () {
    HostRowData makeRowData({
      List<int>? connectionIds,
      bool isConnected = false,
      bool isConnectionStarting = false,
      String? connectionAttemptMessage,
      bool isPinnedToHomeScreen = false,
      bool hasHostThemeAccess = false,
    }) => HostRowData(
      connectionIds: connectionIds ?? <int>[],
      isConnected: isConnected,
      isConnectionStarting: isConnectionStarting,
      connectionAttemptMessage: connectionAttemptMessage,
      previewEntries: const [],
      isPinnedToHomeScreen: isPinnedToHomeScreen,
      hasHostThemeAccess: hasHostThemeAccess,
    );

    test('equal when distinct instances have identical field values', () {
      final a = makeRowData(
        connectionIds: <int>[1, 2],
        isConnected: true,
        hasHostThemeAccess: true,
      );
      final b = makeRowData(
        connectionIds: <int>[1, 2],
        isConnected: true,
        hasHostThemeAccess: true,
      );

      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });

    test('unequal when any field differs', () {
      final baseline = makeRowData(
        connectionIds: <int>[1],
        isConnected: true,
        isConnectionStarting: true,
        connectionAttemptMessage: 'Connecting…',
      );

      expect(
        baseline,
        isNot(
          equals(
            makeRowData(
              connectionIds: <int>[1],
              isConnectionStarting: true,
              connectionAttemptMessage: 'Connecting…',
            ),
          ),
        ),
      );
      expect(
        baseline,
        isNot(
          equals(
            makeRowData(
              connectionIds: <int>[2],
              isConnected: true,
              isConnectionStarting: true,
              connectionAttemptMessage: 'Connecting…',
            ),
          ),
        ),
      );
      expect(
        baseline,
        isNot(
          equals(
            makeRowData(
              connectionIds: <int>[1],
              isConnected: true,
              isConnectionStarting: true,
              connectionAttemptMessage: 'Authenticating…',
            ),
          ),
        ),
      );
      expect(
        baseline,
        isNot(
          equals(
            makeRowData(
              connectionIds: <int>[1],
              isConnected: true,
              isConnectionStarting: true,
              connectionAttemptMessage: 'Connecting…',
              isPinnedToHomeScreen: true,
            ),
          ),
        ),
      );
      expect(
        baseline,
        isNot(
          equals(
            makeRowData(
              connectionIds: <int>[1],
              isConnected: true,
              isConnectionStarting: true,
              connectionAttemptMessage: 'Connecting…',
              hasHostThemeAccess: true,
            ),
          ),
        ),
      );
    });
  });
}
