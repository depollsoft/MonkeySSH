import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
// fake_async is supplied by flutter_test; dependency manifests are outside this job.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_path_verifier.dart';

import '../helpers/mocks.dart';
import '../helpers/test_fixtures.dart';

class _MockSftpClient extends Mock implements SftpClient {
  _MockSftpClient() {
    when(close).thenAnswer((_) async {});
  }
}

/// A [TerminalPathVerifier] for one connection, running in fake time.
class _Harness {
  _Harness(this._async) {
    when(sshClient.sftp).thenAnswer((_) async => sftp);
  }

  final FakeAsync _async;
  final sshClient = MockSshClient();
  final sftp = _MockSftpClient();
  late SshSession session = testSshSession(sshClient, connectionId: 7);
  String directory = '/project';
  bool _mounted = true;

  late final verifier = TerminalPathVerifier(
    currentScope: () => '1:${session.connectionId}:$directory',
    workingDirectory: () => directory,
    activeSession: () => session,
    isMounted: () => _mounted,
    onCacheChanged: () {},
    showMessage: (_) {},
    now: () => DateTime(2026).add(_async.elapsed),
  );

  void showPaths(List<String> paths, {required int milliseconds}) {
    paths.forEach(verifier.primeTerminalFilePathVerification);
    elapse(milliseconds);
  }

  void elapse(int milliseconds) =>
      _async.elapse(Duration(milliseconds: milliseconds));

  T complete<T>(Future<T> future) {
    late T result;
    var done = false;
    future.then((value) {
      result = value;
      done = true;
    });
    _async.flushMicrotasks();
    expect(done, isTrue);
    return result;
  }

  void dispose() {
    _mounted = false;
    verifier
      ..cancelPendingBatch()
      ..disposeTerminalPathVerificationSftp();
    _async.elapse(const Duration(seconds: 11));
  }
}

/// Runs [body] in fake time, then disposes its verifier.
void _testVerifier(String description, void Function(_Harness harness) body) {
  test(description, () {
    fakeAsync((async) {
      final harness = _Harness(async);
      try {
        body(harness);
      } finally {
        harness.dispose();
      }
    });
  });
}

void registerTerminalPathVerifierTests() {
  group('terminal path verification', () {
    for (final (terminalPath, exactExists) in [
      ('lib/main.dart!', true),
      ('lib/src/missing.dart', false),
    ]) {
      test(
        'exact hyperlink verification isolates cached heuristics for $terminalPath',
        () async {
          final sshClient = MockSshClient();
          final sftp = _MockSftpClient();
          final session = testSshSession(sshClient, connectionId: 7);
          final messages = <String>[];
          final verifier = TerminalPathVerifier(
            currentScope: () => '1:7:/project',
            workingDirectory: () => '/project',
            activeSession: () => session,
            isMounted: () => true,
            onCacheChanged: () {},
            showMessage: messages.add,
          );
          addTearDown(() {
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
          });
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((invocation) async {
            final requested = invocation.positionalArguments.single as String;
            if (requested == '/project/lib/src' ||
                requested == '/project/lib/main.dart' ||
                exactExists && requested == '/project/$terminalPath') {
              return SftpFileAttrs();
            }
            // ignore: only_throw_errors
            throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
          });

          final heuristicPath = await verifier.resolveVerifiedTerminalFilePath(
            terminalPath,
          );
          expect(
            heuristicPath,
            exactExists ? '/project/lib/main.dart' : '/project/lib/src',
          );
          for (var attempt = 0; attempt < 2; attempt++) {
            expect(
              await verifier.resolveVerifiedTerminalFilePath(
                terminalPath,
                exact: true,
              ),
              exactExists ? '/project/$terminalPath' : isNull,
            );
          }
          // Exact failures are reported by the explicit-link caller, not twice.
          expect(messages, isEmpty);
          expect(
            await verifier.resolveVerifiedTerminalFilePath(terminalPath),
            heuristicPath,
          );
        },
      );
    }

    _testVerifier(
      'path cache evicts oldest stores and retains reinserted paths',
      (harness) {
        final calls = <String, int>{};
        when(() => harness.sftp.stat(any())).thenAnswer((invocation) async {
          final path = invocation.positionalArguments.single as String;
          calls.update(path, (count) => count + 1, ifAbsent: () => 1);
          return SftpFileAttrs();
        });
        void showPath(int index) =>
            harness.showPaths(['lib/file$index.txt'], milliseconds: 100);

        for (var index = 0; index <= 128; index++) {
          showPath(index);
        }
        expect(calls['/project/lib/file0.txt'], 1);
        showPath(0);
        expect(calls['/project/lib/file0.txt'], 2);
        showPath(129);
        showPath(0);
        expect(calls['/project/lib/file0.txt'], 2);
        showPath(2);
        expect(calls['/project/lib/file2.txt'], 2);
      },
    );

    _testVerifier(
      'stats a shared directory prefix once and caches the shrunken link',
      (harness) {
        final statPaths = <String>[];
        when(() => harness.sftp.stat(any())).thenAnswer((invocation) async {
          final path = invocation.positionalArguments.single as String;
          statPaths.add(path);
          if (path == '/project/src/foo') {
            return SftpFileAttrs();
          }
          // ignore: only_throw_errors
          throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
        });
        harness.showPaths([
          'src/foo/a.cpp',
          'src/foo/b.cpp',
        ], milliseconds: 100);
        // Both files probe their own candidates, but the shared directory
        // prefix is only stat'ed once.
        expect(statPaths, contains('/project/src/foo/a.cpp'));
        expect(statPaths, contains('/project/src/foo/b.cpp'));
        expect(statPaths.where((path) => path == '/project/src/foo'), [
          '/project/src/foo',
        ]);
        expect(
          harness.verifier.interactiveTerminalFilePathCandidate(
            'src/foo/b.cpp',
          ),
          'src/foo',
        );

        // Tapping the shrunken link is a cache hit, not another stat.
        final statCount = statPaths.length;
        expect(
          harness.complete(
            harness.verifier.resolveVerifiedTerminalFilePath('src/foo'),
          ),
          '/project/src/foo',
        );
        expect(statPaths, hasLength(statCount));
      },
    );

    _testVerifier(
      'path batch stops using its SFTP client after session replacement',
      (harness) {
        final sftp = harness.sftp;
        final stat = Completer<SftpFileAttrs>();
        when(() => sftp.stat('/project/lib/first.txt'))
            .thenAnswer((_) => stat.future);
        when(() => sftp.stat('/project/lib/second.txt'))
            .thenAnswer((_) async => SftpFileAttrs());
        harness.showPaths([
          'lib/first.txt',
          'lib/second.txt',
        ], milliseconds: 75);
        verify(() => sftp.stat('/project/lib/first.txt')).called(1);
        harness.session = testSshSession(MockSshClient(), connectionId: 7)
          ..getOrCreateTerminal();
        stat.complete(SftpFileAttrs());
        harness.elapse(0);
        verifyNever(() => sftp.stat('/project/lib/second.txt'));
      },
    );

    for (final pendingHome in [false, true]) {
      _testVerifier(
        'path verification discards a directory change during ${pendingHome ? 'home lookup' : 'stat'}',
        (harness) {
          final home = Completer<String>();
          final stat = Completer<SftpFileAttrs>();
          const oldDirectory = '/old/project';
          const newDirectory = '/new/project';
          final terminalPath = pendingHome ? '~/notes.txt' : 'lib/notes.txt';
          final statPaths = <String>[];
          var homeCalls = 0;
          when(() => harness.sftp.absolute('.')).thenAnswer((_) {
            homeCalls++;
            return homeCalls == 1 ? home.future : Future.value('/new/home');
          });
          when(() => harness.sftp.stat(any())).thenAnswer((invocation) {
            final path = invocation.positionalArguments.single as String;
            statPaths.add(path);
            return path.startsWith(oldDirectory)
                ? stat.future
                : Future.value(SftpFileAttrs());
          });
          harness
            ..directory = oldDirectory
            ..showPaths([terminalPath], milliseconds: 75);
          expect(pendingHome ? homeCalls : statPaths.length, 1);
          harness.directory = newDirectory;
          if (pendingHome) {
            home.complete('/old/home');
          } else {
            stat.complete(SftpFileAttrs());
          }
          harness.elapse(100);
          expect(statPaths, isNot(contains('/old/home/notes.txt')));
          harness.showPaths([terminalPath], milliseconds: 100);
          expect(
            statPaths,
            contains(
              pendingHome
                  ? '/new/home/notes.txt'
                  : '$newDirectory/lib/notes.txt',
            ),
          );
        },
      );
    }

    for (final overflow in [false, true]) {
      _testVerifier(
        'background path verification batches relative path stats with overflow $overflow',
        (harness) {
          const firstPath = 'lib/presentation/screens/terminal_screen.dart';
          const secondPath = 'lib/domain/services/tmux_service.dart';
          const workingDirectory = '/Users/tester/project';
          final firstStatStarted = Completer<void>();
          final firstStatCompleter = Completer<SftpFileAttrs>();
          var secondStatCalls = 0;
          final recentStats = <String>[];
          when(() => harness.sftp.stat(any())).thenAnswer((call) {
            final path = call.positionalArguments.single as String;
            if (path == '$workingDirectory/$firstPath') {
              if (!firstStatStarted.isCompleted) {
                firstStatStarted.complete();
              }
              return firstStatCompleter.future;
            }
            if (path == '$workingDirectory/$secondPath') {
              secondStatCalls++;
            } else {
              recentStats.add(path);
            }
            return Future.value(SftpFileAttrs());
          });
          harness
            ..directory = workingDirectory
            ..showPaths([firstPath, secondPath], milliseconds: 75);
          expect(firstStatStarted.isCompleted, isTrue);
          expect(secondStatCalls, 0);
          if (overflow) {
            for (var index = 0; index < 160; index++) {
              harness.showPaths(['lib/recent$index.txt'], milliseconds: 16);
            }
            expect(recentStats, isEmpty);
          }
          firstStatCompleter.complete(SftpFileAttrs());
          harness.elapse(100);
          verify(() => harness.sftp.stat('$workingDirectory/$firstPath'))
              .called(1);
          if (overflow) {
            expect(secondStatCalls, 0);
            expect(recentStats, hasLength(128));
            expect(recentStats.first, '$workingDirectory/lib/recent32.txt');
            expect(recentStats.last, '$workingDirectory/lib/recent159.txt');
            return;
          }
          verify(harness.sshClient.sftp).called(1);
          verify(() => harness.sftp.stat('$workingDirectory/$secondPath'))
              .called(1);
        },
      );
    }

    for (final failure in [
      'synchronous open',
      'asynchronous open',
      'recoverable open',
      'recoverable stat',
    ]) {
      _testVerifier(
        'background path verification stops retrying after $failure failure',
        (harness) {
          final sshClient = harness.sshClient;
          final sftp = harness.sftp;
          var openCalls = 0;
          var statCalls = 0;
          when(sshClient.sftp).thenAnswer((_) {
            openCalls++;
            if (failure == 'synchronous open') {
              throw StateError('SFTP unavailable');
            }
            if (failure != 'recoverable stat') {
              return Future.error(
                failure == 'asynchronous open'
                    ? StateError('SFTP unavailable')
                    : SSHStateError('SFTP unavailable'),
              );
            }
            return Future.value(sftp);
          });
          when(() => sftp.stat(any())).thenAnswer((_) {
            statCalls++;
            return Future.error(SSHStateError('SFTP unavailable'));
          });
          final timers = <Timer>[];
          runZoned(
            () {
              harness.showPaths([
                'lib/first.txt',
                'lib/second.txt',
              ], milliseconds: 75);
              expect(openCalls, 1);
              expect(statCalls, failure == 'recoverable stat' ? 1 : 0);
              for (var tick = 0; tick < 4; tick++) {
                harness.elapse(11000);
              }
              expect(openCalls, 1);
              expect(statCalls, failure == 'recoverable stat' ? 1 : 0);
              expect(
                timers.where((timer) => timer.isActive),
                isEmpty,
                reason: 'Idle verification must leave no retry timer pending',
              );
            },
            zoneSpecification: ZoneSpecification(
              createTimer: (self, parent, zone, duration, callback) {
                final timer = parent.createTimer(zone, duration, callback);
                timers.add(timer);
                return timer;
              },
            ),
          );
          if (!failure.startsWith('recoverable')) {
            // New output must retry paths whose batch failed.
            final recoveredPaths = <String>[];
            when(sshClient.sftp).thenAnswer((_) async => sftp);
            when(() => sftp.stat(any())).thenAnswer((invocation) async {
              recoveredPaths.add(
                invocation.positionalArguments.single as String,
              );
              return SftpFileAttrs();
            });
            // Separate commands so continuation detection cannot join the
            // previous path with the next command's name.
            harness.showPaths([
              'lib/first.txt',
              'lib/second.txt',
            ], milliseconds: 75);
            expect(recoveredPaths, [
              '/project/lib/first.txt',
              '/project/lib/second.txt',
            ]);
          }
        },
      );
    }

    _testVerifier(
      'background path verification preserves replacement after open timeout',
      (harness) {
        final sshClient = harness.sshClient;
        final sftp = harness.sftp;
        final sftpOpenCompleter = Completer<SftpClient>();
        when(sshClient.sftp).thenAnswer((_) => sftpOpenCompleter.future);

        harness.showPaths(['lib/main.dart'], milliseconds: 75);
        verify(sshClient.sftp).called(1);

        harness.elapse(5001);
        verifyNever(sftp.close);

        // The real terminal timeout handler must release the pending open
        // immediately, so another consumer can recover before it finishes.
        final replacement = _MockSftpClient();
        when(sshClient.sftp).thenAnswer((_) async => replacement);
        final next = harness.session.sftp();
        harness.elapse(0);
        verify(sshClient.sftp).called(1);
        expect(harness.complete(next), same(replacement));

        sftpOpenCompleter.complete(sftp);
        harness.elapse(0);

        verify(sftp.close).called(1);
        verifyNever(replacement.close);
        expect(harness.complete(harness.session.sftp()), same(replacement));
        verifyNever(sshClient.sftp);
      },
    );

    _testVerifier(
      'background path verification discards cached SFTP clients after stat timeout',
      (harness) {
        final sftp = harness.sftp;
        when(() => sftp.stat('/project/lib/main.dart'))
            .thenAnswer((_) => Completer<SftpFileAttrs>().future);

        harness.showPaths(['lib/main.dart'], milliseconds: 75);
        verify(() => sftp.stat('/project/lib/main.dart')).called(1);

        harness.elapse(5001);

        verify(sftp.close).called(1);
      },
    );
  });
}
