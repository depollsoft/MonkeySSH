import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
// fake_async is supplied by flutter_test; dependency manifests are outside this job.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_path_verifier.dart';

class _MockSshClient extends Mock implements SSHClient {}

class _MockSftpClient extends Mock implements SftpClient {
  _MockSftpClient() {
    when(close).thenAnswer((_) async {});
  }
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
          final sshClient = _MockSshClient();
          final sftp = _MockSftpClient();
          final session = SshSession(
            connectionId: 7,
            hostId: 1,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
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

    test('path cache evicts oldest stores and retains reinserted paths', () {
      fakeAsync((async) {
        final sshClient = _MockSshClient();
        final session = SshSession(
          connectionId: 7,
          hostId: 1,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        var directory = '/project';
        var mounted = true;
        final verifier = TerminalPathVerifier(
          currentScope: () => '1:${session.connectionId}:$directory',
          workingDirectory: () => directory,
          activeSession: () => session,
          isMounted: () => mounted,
          onCacheChanged: () {},
          showMessage: (_) {},
          now: () => DateTime(2026).add(async.elapsed),
        );

        try {
          final sftp = _MockSftpClient();
          final calls = <String, int>{};
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((invocation) async {
            final path = invocation.positionalArguments.single as String;
            calls.update(path, (count) => count + 1, ifAbsent: () => 1);
            return SftpFileAttrs();
          });
          directory = '/project';
          async
            ..flushMicrotasks()
            ..elapse(const Duration(milliseconds: 100));
          void showPath(int index) {
            verifier.primeTerminalFilePathVerification('lib/file$index.txt');
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 100))
              ..flushMicrotasks();
          }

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
          mounted = false;
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
          async.flushMicrotasks();
        } finally {
          mounted = false;
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
        }
      });
    });

    test(
      'stats a shared directory prefix once and caches the shrunken link',
      () {
        fakeAsync((async) {
          final sshClient = _MockSshClient();
          final session = SshSession(
            connectionId: 7,
            hostId: 1,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          var mounted = true;
          final verifier = TerminalPathVerifier(
            currentScope: () => '1:${session.connectionId}:/project',
            workingDirectory: () => '/project',
            activeSession: () => session,
            isMounted: () => mounted,
            onCacheChanged: () {},
            showMessage: (_) {},
            now: () => DateTime(2026).add(async.elapsed),
          );

          try {
            final sftp = _MockSftpClient();
            final statPaths = <String>[];
            when(sshClient.sftp).thenAnswer((_) async => sftp);
            when(() => sftp.stat(any())).thenAnswer((invocation) async {
              final path = invocation.positionalArguments.single as String;
              statPaths.add(path);
              if (path == '/project/src/foo') {
                return SftpFileAttrs();
              }
              // ignore: only_throw_errors
              throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
            });
            verifier
              ..primeTerminalFilePathVerification('src/foo/a.cpp')
              ..primeTerminalFilePathVerification('src/foo/b.cpp');
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 100))
              ..flushMicrotasks();
            // Both files probe their own candidates, but the shared directory
            // prefix is only stat'ed once.
            expect(statPaths, contains('/project/src/foo/a.cpp'));
            expect(statPaths, contains('/project/src/foo/b.cpp'));
            expect(statPaths.where((path) => path == '/project/src/foo'), [
              '/project/src/foo',
            ]);
            expect(
              verifier.interactiveTerminalFilePathCandidate('src/foo/b.cpp'),
              'src/foo',
            );

            // Tapping the shrunken link is a cache hit, not another stat.
            final statCount = statPaths.length;
            String? resolved;
            verifier
                .resolveVerifiedTerminalFilePath('src/foo')
                .then((value) => resolved = value);
            async.flushMicrotasks();
            expect(resolved, '/project/src/foo');
            expect(statPaths, hasLength(statCount));
          } finally {
            mounted = false;
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
          }
        });
      },
    );

    test(
      'path batch stops using its SFTP client after session replacement',
      () {
        fakeAsync((async) {
          final sshClient = _MockSshClient();
          var session = SshSession(
            connectionId: 7,
            hostId: 1,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          var directory = '/project';
          var mounted = true;
          final verifier = TerminalPathVerifier(
            currentScope: () => '1:${session.connectionId}:$directory',
            workingDirectory: () => directory,
            activeSession: () => session,
            isMounted: () => mounted,
            onCacheChanged: () {},
            showMessage: (_) {},
            now: () => DateTime(2026).add(async.elapsed),
          );

          try {
            final sftp = _MockSftpClient();
            final stats = <String, Completer<SftpFileAttrs>>{};
            when(sshClient.sftp).thenAnswer((_) async => sftp);
            when(() => sftp.stat(any())).thenAnswer((invocation) {
              final path = invocation.positionalArguments.single as String;
              return (stats[path] = Completer()).future;
            });
            directory = '/project';
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 100));
            for (var index = 0; index < 9; index++) {
              verifier.primeTerminalFilePathVerification('lib/file$index.txt');
            }
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 75));
            expect(stats, hasLength(8));
            session = SshSession(
              connectionId: session.connectionId,
              hostId: 1,
              client: _MockSshClient(),
              config: session.config,
            )..getOrCreateTerminal();
            for (final stat in stats.values) {
              stat.complete(SftpFileAttrs());
            }
            async.flushMicrotasks();
            expect(stats, hasLength(8));
            mounted = false;
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
            async.flushMicrotasks();
          } finally {
            mounted = false;
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
          }
        });
      },
    );

    for (final pendingHome in [false, true]) {
      test(
        'path verification discards a directory change during ${pendingHome ? 'home lookup' : 'stat'}',
        () {
          fakeAsync((async) {
            final sshClient = _MockSshClient();
            final session = SshSession(
              connectionId: 7,
              hostId: 1,
              client: sshClient,
              config: const SshConnectionConfig(
                hostname: 'terminal.example.com',
                port: 22,
                username: 'root',
              ),
            );
            var directory = '/project';
            var mounted = true;
            final verifier = TerminalPathVerifier(
              currentScope: () => '1:${session.connectionId}:$directory',
              workingDirectory: () => directory,
              activeSession: () => session,
              isMounted: () => mounted,
              onCacheChanged: () {},
              showMessage: (_) {},
              now: () => DateTime(2026).add(async.elapsed),
            );

            try {
              final sftp = _MockSftpClient();
              final home = Completer<String>();
              final stat = Completer<SftpFileAttrs>();
              const oldDirectory = '/old/project';
              const newDirectory = '/new/project';
              final terminalPath = pendingHome
                  ? '~/notes.txt'
                  : 'lib/notes.txt';
              final statPaths = <String>[];
              var homeCalls = 0;
              when(sshClient.sftp).thenAnswer((_) async => sftp);
              when(() => sftp.absolute('.')).thenAnswer((_) {
                homeCalls++;
                return homeCalls == 1 ? home.future : Future.value('/new/home');
              });
              when(() => sftp.stat(any())).thenAnswer((invocation) {
                final path = invocation.positionalArguments.single as String;
                statPaths.add(path);
                return path.startsWith(oldDirectory)
                    ? stat.future
                    : Future.value(SftpFileAttrs());
              });
              directory = oldDirectory;
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              verifier.primeTerminalFilePathVerification(terminalPath);
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 75));
              expect(pendingHome ? homeCalls : statPaths.length, 1);
              directory = newDirectory;
              async.flushMicrotasks();
              if (pendingHome) {
                home.complete('/old/home');
              } else {
                stat.complete(SftpFileAttrs());
              }
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              expect(statPaths, isNot(contains('/old/home/notes.txt')));
              verifier.primeTerminalFilePathVerification(terminalPath);
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              expect(
                statPaths,
                contains(
                  pendingHome
                      ? '/new/home/notes.txt'
                      : '$newDirectory/lib/notes.txt',
                ),
              );
              mounted = false;
              verifier
                ..cancelPendingBatch()
                ..disposeTerminalPathVerificationSftp();
              async.flushMicrotasks();
            } finally {
              mounted = false;
              verifier
                ..cancelPendingBatch()
                ..disposeTerminalPathVerificationSftp();
            }
          });
        },
      );
    }

    for (final overflow in [false, true]) {
      test(
        'background path verification batches relative path stats with overflow $overflow',
        () {
          fakeAsync((async) {
            final sshClient = _MockSshClient();
            final session = SshSession(
              connectionId: 7,
              hostId: 1,
              client: sshClient,
              config: const SshConnectionConfig(
                hostname: 'terminal.example.com',
                port: 22,
                username: 'root',
              ),
            );
            var directory = '/project';
            var mounted = true;
            final verifier = TerminalPathVerifier(
              currentScope: () => '1:${session.connectionId}:$directory',
              workingDirectory: () => directory,
              activeSession: () => session,
              isMounted: () => mounted,
              onCacheChanged: () {},
              showMessage: (_) {},
              now: () => DateTime(2026).add(async.elapsed),
            );
            T complete<T>(Future<T> future) {
              late T result;
              var done = false;
              future.then((value) {
                result = value;
                done = true;
              });
              async.flushMicrotasks();
              expect(done, isTrue);
              return result;
            }

            try {
              const firstPath = 'lib/presentation/screens/terminal_screen.dart';
              const secondPath = 'lib/domain/services/tmux_service.dart';
              const workingDirectory = '/Users/tester/project';
              final sftp = _MockSftpClient();
              final firstStatStarted = Completer<void>();
              final firstStatCompleter = Completer<SftpFileAttrs>();
              var secondStatCalls = 0;
              final recentStats = <String>[];
              when(sshClient.sftp).thenAnswer((_) async => sftp);
              when(() => sftp.stat(any())).thenAnswer((call) {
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
              directory = workingDirectory;
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              verifier
                ..primeTerminalFilePathVerification(firstPath)
                ..primeTerminalFilePathVerification(secondPath);
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 75));
              complete(
                firstStatStarted.future.timeout(const Duration(seconds: 1)),
              );
              expect(secondStatCalls, 1);
              if (overflow) {
                for (var index = 0; index < 160; index++) {
                  verifier.primeTerminalFilePathVerification(
                    'lib/recent$index.txt',
                  );
                  async
                    ..flushMicrotasks()
                    ..elapse(const Duration(milliseconds: 16));
                }
                expect(recentStats, isEmpty);
              }
              firstStatCompleter.complete(SftpFileAttrs());
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              verify(() => sftp.stat('$workingDirectory/$firstPath')).called(1);
              if (overflow) {
                expect(recentStats, hasLength(128));
                expect(recentStats.first, '$workingDirectory/lib/recent32.txt');
                expect(recentStats.last, '$workingDirectory/lib/recent159.txt');
                return;
              }
              verify(sshClient.sftp).called(1);
              verify(() => sftp.stat('$workingDirectory/$secondPath'))
                  .called(1);
            } finally {
              mounted = false;
              verifier
                ..cancelPendingBatch()
                ..disposeTerminalPathVerificationSftp();
            }
          });
        },
      );
    }

    for (final failure in [
      'synchronous open',
      'asynchronous open',
      'recoverable open',
      'recoverable stat',
    ]) {
      test(
        'background path verification stops retrying after $failure failure',
        () {
          fakeAsync((async) {
            final sshClient = _MockSshClient();
            final session = SshSession(
              connectionId: 7,
              hostId: 1,
              client: sshClient,
              config: const SshConnectionConfig(
                hostname: 'terminal.example.com',
                port: 22,
                username: 'root',
              ),
            );
            var directory = '/project';
            var mounted = true;
            final verifier = TerminalPathVerifier(
              currentScope: () => '1:${session.connectionId}:$directory',
              workingDirectory: () => directory,
              activeSession: () => session,
              isMounted: () => mounted,
              onCacheChanged: () {},
              showMessage: (_) {},
              now: () => DateTime(2026).add(async.elapsed),
            );

            try {
              final sftp = _MockSftpClient();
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
              directory = '/project';
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 100));
              final timers = <Timer>[];
              runZoned(
                () {
                  verifier
                    ..primeTerminalFilePathVerification('lib/first.txt')
                    ..primeTerminalFilePathVerification('lib/second.txt');
                  async
                    ..flushMicrotasks()
                    ..elapse(const Duration(milliseconds: 75));
                  expect(openCalls, 1);
                  expect(statCalls, failure == 'recoverable stat' ? 2 : 0);
                  for (var tick = 0; tick < 4; tick++) {
                    async.elapse(const Duration(seconds: 11));
                  }
                  expect(openCalls, 1);
                  expect(statCalls, failure == 'recoverable stat' ? 2 : 0);
                  expect(
                    timers.where((timer) => timer.isActive),
                    isEmpty,
                    reason:
                        'Idle verification must leave no retry timer pending',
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
                verifier
                  ..primeTerminalFilePathVerification('lib/first.txt')
                  ..primeTerminalFilePathVerification('lib/second.txt');
                async
                  ..flushMicrotasks()
                  ..elapse(const Duration(milliseconds: 75));
                expect(recoveredPaths, [
                  '/project/lib/first.txt',
                  '/project/lib/second.txt',
                ]);
              }
              mounted = false;
              verifier
                ..cancelPendingBatch()
                ..disposeTerminalPathVerificationSftp();
              async.flushMicrotasks();
            } finally {
              mounted = false;
              verifier
                ..cancelPendingBatch()
                ..disposeTerminalPathVerificationSftp();
            }
          });
        },
      );
    }

    test(
      'background path verification preserves replacement after open timeout',
      () {
        fakeAsync((async) {
          final sshClient = _MockSshClient();
          final session = SshSession(
            connectionId: 7,
            hostId: 1,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          var directory = '/project';
          var mounted = true;
          final verifier = TerminalPathVerifier(
            currentScope: () => '1:${session.connectionId}:$directory',
            workingDirectory: () => directory,
            activeSession: () => session,
            isMounted: () => mounted,
            onCacheChanged: () {},
            showMessage: (_) {},
            now: () => DateTime(2026).add(async.elapsed),
          );
          T complete<T>(Future<T> future) {
            late T result;
            var done = false;
            future.then((value) {
              result = value;
              done = true;
            });
            async.flushMicrotasks();
            expect(done, isTrue);
            return result;
          }

          try {
            const relativePath =
                'lib/presentation/screens/terminal_screen.dart';
            const workingDirectory = '/Users/tester/project';
            final sftp = _MockSftpClient();
            final sftpOpenCompleter = Completer<SftpClient>();

            when(sshClient.sftp).thenAnswer((_) => sftpOpenCompleter.future);
            directory = workingDirectory;
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 100));

            verifier.primeTerminalFilePathVerification(relativePath);
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 75));
            verify(sshClient.sftp).called(1);

            async.elapse(const Duration(seconds: 5, milliseconds: 1));
            verifyNever(sftp.close);

            // The real terminal timeout handler must release the pending open
            // immediately, so another consumer can recover before it finishes.
            final replacement = _MockSftpClient();
            when(sshClient.sftp).thenAnswer((_) async => replacement);
            final next = session.sftp();
            async.flushMicrotasks();
            verify(sshClient.sftp).called(1);
            expect(complete(next), same(replacement));

            sftpOpenCompleter.complete(sftp);
            async.flushMicrotasks();

            verify(sftp.close).called(1);
            verifyNever(replacement.close);
            expect(complete(session.sftp()), same(replacement));
            verifyNever(sshClient.sftp);

            mounted = false;
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
            async.elapse(const Duration(seconds: 11));
          } finally {
            mounted = false;
            verifier
              ..cancelPendingBatch()
              ..disposeTerminalPathVerificationSftp();
          }
        });
      },
    );

    test('background path verification discards cached SFTP clients after stat timeout', () {
      fakeAsync((async) {
        final sshClient = _MockSshClient();
        final session = SshSession(
          connectionId: 7,
          hostId: 1,
          client: sshClient,
          config: const SshConnectionConfig(
            hostname: 'terminal.example.com',
            port: 22,
            username: 'root',
          ),
        );
        var directory = '/project';
        var mounted = true;
        final verifier = TerminalPathVerifier(
          currentScope: () => '1:${session.connectionId}:$directory',
          workingDirectory: () => directory,
          activeSession: () => session,
          isMounted: () => mounted,
          onCacheChanged: () {},
          showMessage: (_) {},
          now: () => DateTime(2026).add(async.elapsed),
        );
        T complete<T>(Future<T> future) {
          late T result;
          var done = false;
          future.then((value) {
            result = value;
            done = true;
          });
          async.flushMicrotasks();
          expect(done, isTrue);
          return result;
        }

        try {
          const relativePath = 'lib/presentation/screens/terminal_screen.dart';
          const workingDirectory = '/Users/tester/project';
          final sftp = _MockSftpClient();
          final statStarted = Completer<void>();
          final statCompleter = Completer<SftpFileAttrs>();

          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.stat('$workingDirectory/$relativePath'))
              .thenAnswer((_) {
                if (!statStarted.isCompleted) {
                  statStarted.complete();
                }
                return statCompleter.future;
              });
          directory = workingDirectory;
          async
            ..flushMicrotasks()
            ..elapse(const Duration(milliseconds: 100));

          verifier.primeTerminalFilePathVerification(relativePath);
          async
            ..flushMicrotasks()
            ..elapse(const Duration(milliseconds: 75));
          complete(statStarted.future.timeout(const Duration(seconds: 1)));

          async.elapse(const Duration(seconds: 5, milliseconds: 1));

          verify(sftp.close).called(1);

          mounted = false;
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
          async.elapse(const Duration(seconds: 11));
        } finally {
          mounted = false;
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
        }
      });
    });

    group('several paths at once', () {
      /// Checks [paths] on a fake clock, on a server that takes 100 ms per
      /// answer. Every change of the cache asks for all paths again, like a
      /// repaint of the screen that shows them.
      void checking(
        List<String> paths,
        void Function(
          FakeAsync async,
          TerminalPathVerifier verifier,
          List<Duration> repaints,
        )
        body, {
        required Future<SftpFileAttrs> Function(String remotePath) stat,
      }) {
        fakeAsync((async) {
          final sshClient = _MockSshClient();
          final sftp = _MockSftpClient();
          final session = SshSession(
            connectionId: 7,
            hostId: 1,
            client: sshClient,
            config: const SshConnectionConfig(
              hostname: 'terminal.example.com',
              port: 22,
              username: 'root',
            ),
          );
          final repaints = <Duration>[];
          void Function()? paint;
          final verifier = TerminalPathVerifier(
            currentScope: () => '1:7:/project',
            workingDirectory: () => '/project',
            activeSession: () => session,
            isMounted: () => true,
            onCacheChanged: () {
              repaints.add(async.elapsed);
              paint!();
            },
            showMessage: (_) {},
            now: () => DateTime(2026).add(async.elapsed),
          );
          paint = () =>
              paths.forEach(verifier.primeTerminalFilePathVerification);
          when(sshClient.sftp).thenAnswer((_) async => sftp);
          when(() => sftp.stat(any())).thenAnswer((invocation) async {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            return stat(invocation.positionalArguments.single as String);
          });
          paint();
          // The batch starts after a pause that collects paths.
          async.elapse(const Duration(milliseconds: 50));
          body(async, verifier, repaints);
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
          async.elapse(const Duration(seconds: 11));
        });
      }

      Never missing() {
        // ignore: only_throw_errors
        throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
      }

      List<String> linked(TerminalPathVerifier verifier, List<String> paths) =>
          paths.where(verifier.isInteractiveTerminalFilePath).toList();

      test(
        'checks eight paths per round trip and shows links as they are found',
        () {
          final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
          final asked = <String>[];
          checking(
            paths,
            (async, verifier, repaints) {
              async.elapse(const Duration(milliseconds: 160));
              expect(linked(verifier, paths), paths.take(8));
              expect(repaints, hasLength(1));

              async.elapse(const Duration(milliseconds: 340));
              expect(linked(verifier, paths), paths);
              expect(repaints, hasLength(5));

              async.elapse(const Duration(minutes: 1));
              expect(asked, [for (final path in paths) '/project/$path']);
              expect(repaints, hasLength(5));
            },
            stat: (path) async {
              asked.add(path);
              return SftpFileAttrs();
            },
          );
        },
      );

      test('repaints once for paths that turn out not to exist', () {
        final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
        checking(paths, (async, verifier, repaints) {
          async.elapse(const Duration(minutes: 1));
          expect(linked(verifier, paths), isEmpty);
          expect(repaints, hasLength(1));
        }, stat: (_) async => missing());
      });

      test('does not ask again for a refused path at every repaint', () {
        final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
        var refused = 0;
        checking(
          paths,
          (async, verifier, repaints) {
            async.elapse(const Duration(minutes: 1));
            expect(linked(verifier, paths), paths.skip(1));
            // Once in the batch and once after its last repaint.
            expect(refused, 2);
          },
          stat: (path) async {
            if (path != '/project/${paths.first}') return SftpFileAttrs();
            refused++;
            // ignore: only_throw_errors
            throw SftpStatusError(SftpStatusCode.permissionDenied, 'denied');
          },
        );
      });

      test('does not hurry when the screen holds more paths than the cache', () {
        final paths = [for (var i = 0; i < 140; i++) 'src/file$i.txt'];
        var asked = 0;
        checking(
          paths,
          (async, verifier, repaints) {
            async.elapse(const Duration(minutes: 1));
            asked = 0;
            repaints.clear();
            async.elapse(const Duration(minutes: 1));
            // Every repaint asks for the 12 paths that fell out. One at a time
            // they take 1.2 s, and the next batch starts 50 ms later.
            expect(asked, lessThanOrEqualTo(60 / 1.25 * 12 + 1));
            expect(repaints.length, lessThanOrEqualTo(60 / 1.25 + 1));
          },
          stat: (_) async {
            asked++;
            return SftpFileAttrs();
          },
        );
      });

      test('gives a server that answers slowly, one by one, its time', () {
        final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
        Future<void>? previous;
        var asked = 0;
        checking(
          paths,
          (async, verifier, repaints) {
            async.elapse(const Duration(seconds: 61));
            expect(linked(verifier, paths), paths);
            expect(asked, 40);

            // It still has five seconds for its next answer, and no more.
            verifier.primeTerminalFilePathVerification('src/silent.txt');
            async.elapse(const Duration(seconds: 6));
            verifier.primeTerminalFilePathVerification('src/silent.txt');
            async.elapse(const Duration(seconds: 9));
            expect(asked, 41);
            async.elapse(const Duration(seconds: 2));
            expect(asked, 42);
          },
          stat: (path) {
            asked++;
            if (path.contains('silent')) return Completer<Never>().future;
            Future<SftpFileAttrs> answer(Future<void>? turn) async {
              await turn;
              await Future<void>.delayed(const Duration(milliseconds: 1500));
              return SftpFileAttrs();
            }

            final attributes = answer(previous);
            previous = attributes;
            return attributes;
          },
        );
      });

      test('shows a link confirmed just before the connection fails', () {
        final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
        checking(
          paths,
          (async, verifier, repaints) {
            async.elapse(const Duration(milliseconds: 130));
            expect(linked(verifier, paths), paths.take(1));
            expect(repaints, hasLength(1));

            // The checks that fail again after the pause change nothing.
            async.elapse(const Duration(minutes: 1));
            expect(repaints, hasLength(1));
          },
          stat: (path) async {
            if (path == '/project/${paths.first}') return SftpFileAttrs();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return Future.error(SSHStateError('Connection closed'));
          },
        );
      });

      test('stops every check when the connection fails and then pauses', () {
        final paths = [for (var i = 0; i < 40; i++) 'src/file$i.txt'];
        var asked = 0;
        checking(
          paths,
          (async, verifier, repaints) {
            async.elapse(const Duration(seconds: 9));
            expect(linked(verifier, paths), paths.take(8));
            expect(asked, 16);

            // Fresh output waits for the pause to end.
            paths.forEach(verifier.primeTerminalFilePathVerification);
            async.elapse(const Duration(seconds: 1));
            expect(asked, 16);
            async.elapse(const Duration(seconds: 2));
            expect(linked(verifier, paths), paths);
          },
          stat: (_) {
            asked++;
            return asked > 8 && asked <= 16
                ? Future.error(SSHStateError('Connection closed'))
                : Future.value(SftpFileAttrs());
          },
        );
      });
    });
  });
}
