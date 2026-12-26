import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
// fake_async is supplied by flutter_test; dependency manifests are outside this job.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

void registerTmuxWindowLoaderTests() {
  group('tmux window loading', () {
    const windows = [
      TmuxWindow(
        index: 1,
        name: 'agent',
        paneTitle: '✨ Editing main.dart',
        isActive: true,
      ),
    ];
    for (final failOldLoad in [false, true]) {
      test(
        'bar recovery discards an old ${failOldLoad ? 'error' : 'result'}',
        () {
          fakeAsync((async) {
            final oldLoad = Completer<List<TmuxWindow>>();
            final freshLoad = Completer<List<TmuxWindow>>();
            var calls = 0;
            Future<List<TmuxWindow>> fetch() {
              calls++;
              if (calls == 1) return oldLoad.future;
              if (calls == 2) {
                return Future.value(const [
                  TmuxWindow(index: 0, name: 'recovered', isActive: true),
                ]);
              }
              return freshLoad.future;
            }

            final state = _LoaderState(fetch);
            final loader = state.loader;
            unawaited(loader.load());
            async.flushMicrotasks();
            expect(calls, 1);
            loader.invalidate();
            fetch().then((windows) => state.windows = windows);
            unawaited(loader.load());
            async.elapse(const Duration(milliseconds: 500));
            expect(calls, 2);
            if (failOldLoad) {
              oldLoad.completeError(StateError('old load'));
            } else {
              oldLoad.complete(const [
                TmuxWindow(index: 0, name: 'stale', isActive: true),
              ]);
            }
            async.flushMicrotasks();
            expect(calls, 3);
            expect(
              state.windows?.map((window) => window.name),
              isNot(contains('stale')),
            );
            async.elapse(const Duration(seconds: 1));
            freshLoad.complete(const [
              TmuxWindow(index: 0, name: 'fresh', isActive: true),
            ]);
            async.flushMicrotasks();
            expect(state.windows!.single.name, 'fresh');
            expect(calls, 3);
            loader.dispose();
          });
        },
      );
    }

    for (final (dispose, fail) in [
      (true, false),
      (true, true),
      (false, true),
    ]) {
      test(
        dispose
            ? 'does not run queued reload after disposal, failure=$fail'
            : 'ignores late failure after a newer window snapshot',
        () {
          fakeAsync((async) {
            final pending = Completer<List<TmuxWindow>>();
            var calls = 0;
            final state = _LoaderState(() {
              calls++;
              return pending.future;
            });
            unawaited(state.loader.load());
            async.flushMicrotasks();
            if (dispose) {
              unawaited(state.loader.load());
              state.loader.dispose();
            } else {
              state.loader.invalidate();
              state.windows = windows;
              expect(
                state.windows!.where(
                  (w) => w.displayTitle == '✨ Editing main.dart',
                ),
                hasLength(1),
              );
            }
            if (fail) {
              pending.completeError(Exception('late window failure'));
            } else {
              pending.complete(windows);
            }
            async
              ..flushMicrotasks()
              ..elapse(const Duration(seconds: 2));
            expect(state.error, isNull);
            expect(calls, 1);
            if (!dispose) {
              expect(
                state.windows!.where(
                  (w) => w.displayTitle == '✨ Editing main.dart',
                ),
                hasLength(1),
              );
              expect(
                state.windows,
                isNotNull,
                reason:
                    'The loaded snapshot remains available instead of pending',
              );
              state.loader.dispose();
            }
          });
        },
      );
    }

    test('a window snapshot does not discard a structural reload', () async {
      // @2 closed; the reload is in flight when a snapshot for @1 arrives.
      final pending = Completer<List<TmuxWindow>>();
      var calls = 0;
      final state =
          _LoaderState(() {
              calls++;
              return pending.future;
            })
            ..windows = const [
              TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
              TmuxWindow(index: 2, name: 'two', isActive: false, id: '@2'),
            ];
      final load = state.loader.load();
      const snapshot = TmuxWindowSnapshotEvent(
        TmuxWindow(index: 1, name: 'renamed', isActive: true, id: '@1'),
      );
      state.loader.recordSnapshot(snapshot);
      state.windows = applyTmuxWindowChangeEvent(state.windows!, snapshot);
      pending.complete(const [
        TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
      ]);
      await load;
      expect(state.windows!.map((w) => w.name), ['renamed']);
      expect(calls, 1);
      state.loader.dispose();
    });

    test('a window snapshot keeps a failed structural reload retrying', () {
      // @2 closed; the reload fails while a snapshot for @1 arrives. Only a
      // structural reload can drop @2, so the retry must still run.
      fakeAsync((async) {
        var calls = 0;
        final state =
            _LoaderState(() {
                calls++;
                return calls == 1
                    ? Future<List<TmuxWindow>>.error(Exception('transient'))
                    : Future.value(const [
                        TmuxWindow(
                          index: 1,
                          name: 'one',
                          isActive: true,
                          id: '@1',
                        ),
                      ]);
              })
              ..windows = const [
                TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
                TmuxWindow(index: 2, name: 'two', isActive: false, id: '@2'),
              ];
        unawaited(state.loader.load());
        state.loader.recordSnapshot(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(index: 1, name: 'renamed', isActive: true, id: '@1'),
          ),
        );
        async.flushMicrotasks();
        expect(calls, 1);
        expect(state.error, isNotNull);
        async.elapse(const Duration(seconds: 2));
        expect(calls, 2, reason: 'the snapshot must not cancel the retry');
        expect(state.error, isNull);
        expect(state.windows!.map((w) => w.id), ['@1']);
        state.loader.dispose();
      });
    });

    test('a window snapshot does not complete an empty reload', () {
      // The reload replies [] while a snapshot for @1 arrives. Replaying it
      // onto the empty reply would pass off a partial list as complete.
      fakeAsync((async) {
        var calls = 0;
        final pending = Completer<List<TmuxWindow>>();
        const cached = [
          TmuxWindow(index: 1, name: 'one', isActive: true, id: '@1'),
          TmuxWindow(index: 2, name: 'two', isActive: false, id: '@2'),
        ];
        final state = _LoaderState(() {
          calls++;
          return calls == 1 ? pending.future : Future.value(cached);
        })..windows = cached;
        unawaited(state.loader.load());
        state.loader.recordSnapshot(
          const TmuxWindowSnapshotEvent(
            TmuxWindow(index: 1, name: 'renamed', isActive: true, id: '@1'),
          ),
        );
        pending.complete(const []);
        async.flushMicrotasks();
        expect(state.windows!.map((w) => w.id), ['@1', '@2']);
        expect(state.loader.lastResultAuthoritative, isFalse);
        async.elapse(const Duration(seconds: 2));
        expect(calls, 2, reason: 'the empty reply must still be retried');
        expect(state.loader.lastResultAuthoritative, isTrue);
        state.loader.dispose();
      });
    });

    test('recovers from a transient empty window reload', () {
      fakeAsync((async) {
        var calls = 0;
        final state = _LoaderState(
          () => Future.value(calls++ == 0 ? const [] : windows),
        );
        unawaited(state.loader.load());
        async.flushMicrotasks();
        expect(
          state.windows?.where(
                (w) => w.displayTitle == '✨ Editing main.dart',
              ) ??
              [],
          isEmpty,
        );
        async.elapse(const Duration(seconds: 2));
        expect(
          state.windows!.where((w) => w.displayTitle == '✨ Editing main.dart'),
          hasLength(1),
        );
        state.loader.dispose();
      });
    });

    test('keeps the last windows for three empty reloads in a row', () {
      fakeAsync((async) {
        final state = _LoaderState(() => Future.value(const []))
          ..windows = windows;
        unawaited(state.loader.load());
        async.flushMicrotasks();
        for (var retry = 0; retry < 3; retry++) {
          expect(state.windows, windows);
          async.elapse(resolveTmuxWindowReloadRetryDelay(retry));
        }
        expect(state.windows, isNull);
        state.loader.dispose();
      });
    });

    test('contains SSH channel errors while loading windows', () {
      fakeAsync((async) {
        var calls = 0;
        final state = _LoaderState(() {
          calls++;
          return Future.error(
            SSHChannelOpenError(1, 'administratively prohibited'),
          );
        });
        var completed = false;
        unawaited(state.loader.load().then((_) => completed = true));
        async.flushMicrotasks();
        expect(
          completed,
          isTrue,
          reason: 'The channel error is contained by load',
        );
        expect(calls, 1);
        expect(state.error?.error, isA<SSHChannelOpenError>());
        state.loader.dispose();
      });
    });
  });
}

class _LoaderState {
  _LoaderState(Future<List<TmuxWindow>> Function() fetch) {
    loader = TmuxWindowLoader(
      fetch: fetch,
      currentWindows: () => windows,
      connectionId: () => 7,
      onChanged: (next, failure, {required shouldRecover}) {
        windows = next;
        error = failure;
      },
    );
  }
  late final TmuxWindowLoader loader;
  List<TmuxWindow>? windows;
  AsyncError? error;
}
