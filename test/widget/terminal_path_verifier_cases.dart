import 'dart:async';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
// fake_async is supplied by flutter_test; dependency manifests are outside this job.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_path_verifier.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_screen_policy.dart';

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

    test('a file written after its path was printed can be opened', () {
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
        final files = {'/project/src/docs'};
        when(sshClient.sftp).thenAnswer((_) async => sftp);
        when(() => sftp.stat(any())).thenAnswer((invocation) async {
          if (files.contains(invocation.positionalArguments.single)) {
            return SftpFileAttrs();
          }
          // ignore: only_throw_errors
          throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
        });
        var changes = 0;
        final verifier = TerminalPathVerifier(
          currentScope: () => '1:7:/project',
          workingDirectory: () => '/project',
          activeSession: () => session,
          isMounted: () => true,
          onCacheChanged: () => changes++,
          showMessage: (_) {},
          now: () => DateTime(2026).add(async.elapsed),
        );
        void repaint() {
          verifier
            ..primeTerminalFilePathVerification('src/docs/plan.md')
            ..primeTerminalFilePathVerification('src/docs/notes.md');
          async.elapse(const Duration(milliseconds: 100));
        }

        String? tap(String path, {bool exact = false}) {
          String? resolved;
          verifier
              .resolveVerifiedTerminalFilePath(path, exact: exact)
              .then((value) => resolved = value);
          async.flushMicrotasks();
          return resolved;
        }

        repaint();
        expect(tap('src/docs/plan.md'), '/project/src/docs');
        expect(tap('src/docs/plan.md', exact: true), isNull);
        expect(changes, 1);

        files.addAll([
          '/project/src/docs/plan.md',
          '/project/src/docs/notes.md',
        ]);
        expect(
          tap('src/docs/plan.md', exact: true),
          '/project/src/docs/plan.md',
        );
        expect(tap('src/docs/plan.md'), '/project/src/docs/plan.md');

        // The link grows by itself, but not by probing on every repaint.
        clearInteractions(sftp);
        repaint();
        verifyNever(() => sftp.stat(any()));
        async.elapse(const Duration(seconds: 30));
        repaint();
        expect(
          verifier.interactiveTerminalFilePathCandidate('src/docs/notes.md'),
          'src/docs/notes.md',
        );
        expect(changes, 2);
        verifier.disposeTerminalPathVerificationSftp();
      });
    });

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

          for (var index = 0; index <= 1024; index++) {
            showPath(index);
          }
          expect(calls['/project/lib/file0.txt'], 1);
          showPath(0);
          expect(calls['/project/lib/file0.txt'], 2);
          showPath(1025);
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
            final stat = Completer<SftpFileAttrs>();
            when(sshClient.sftp).thenAnswer((_) async => sftp);
            when(() => sftp.stat(any())).thenAnswer((_) => stat.future);
            when(() => sftp.stat('/project/lib/second.txt'))
                .thenAnswer((_) async => SftpFileAttrs());
            directory = '/project';
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 100));
            verifier.primeTerminalFilePathVerification('lib/first.txt');
            // Fill every slot, so the second path waits for a free one.
            for (var index = 1; index < 16; index++) {
              verifier.primeTerminalFilePathVerification('lib/busy$index.txt');
            }
            verifier.primeTerminalFilePathVerification('lib/second.txt');
            async
              ..flushMicrotasks()
              ..elapse(const Duration(milliseconds: 75));
            verify(() => sftp.stat('/project/lib/first.txt')).called(1);
            session = SshSession(
              connectionId: session.connectionId,
              hostId: 1,
              client: _MockSshClient(),
              config: session.config,
            )..getOrCreateTerminal();
            stat.complete(SftpFileAttrs());
            async.flushMicrotasks();
            verifyNever(() => sftp.stat('/project/lib/second.txt'));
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
                if (path.startsWith('$workingDirectory/lib/busy')) {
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
              verifier.primeTerminalFilePathVerification(firstPath);
              if (overflow) {
                // Fill every slot, so the paths after these stay queued.
                for (var index = 1; index < 16; index++) {
                  verifier.primeTerminalFilePathVerification(
                    'lib/busy$index.txt',
                  );
                }
              }
              verifier.primeTerminalFilePathVerification(secondPath);
              async
                ..flushMicrotasks()
                ..elapse(const Duration(milliseconds: 75));
              complete(
                firstStatStarted.future.timeout(const Duration(seconds: 1)),
              );
              expect(secondStatCalls, overflow ? 0 : 1);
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
                expect(secondStatCalls, 0);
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

    group('of many paths at once', () {
      SftpStatusError missing() =>
          SftpStatusError(SftpStatusCode.noSuchFile, 'missing');

      /// Runs [body] with a verifier whose screen shows [paths], and queues
      /// them again on every refresh as the terminal does.
      void withScreen(
        List<String> paths,
        Future<SftpFileAttrs> Function(FakeAsync async, String path) stat,
        void Function(
          FakeAsync async,
          TerminalPathVerifier verifier,
          _MockSftpClient sftp,
          List<Duration> refreshes,
        )
        body, {
        Future<String> Function()? home,
      }) => fakeAsync((async) {
        final sshClient = _MockSshClient();
        final sftp = _MockSftpClient();
        when(sshClient.sftp).thenAnswer((_) async => sftp);
        when(() => sftp.stat(any())).thenAnswer(
          (call) => stat(async, call.positionalArguments.single as String),
        );
        if (home != null) {
          when(() => sftp.absolute('.')).thenAnswer((_) => home());
        }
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
        final refreshes = <Duration>[];
        late final TerminalPathVerifier verifier;
        void refresh() =>
            paths.forEach(verifier.primeTerminalFilePathVerification);
        verifier = TerminalPathVerifier(
          currentScope: () => '1:7:/project',
          workingDirectory: () => '/project',
          activeSession: () => session,
          isMounted: () => mounted,
          onCacheChanged: () {
            refreshes.add(async.elapsed);
            scheduleMicrotask(refresh);
          },
          showMessage: (_) {},
          now: () => DateTime(2026).add(async.elapsed),
        );
        refresh();
        try {
          body(async, verifier, sftp, refreshes);
        } finally {
          mounted = false;
          verifier
            ..cancelPendingBatch()
            ..disposeTerminalPathVerificationSftp();
          async.elapse(const Duration(minutes: 1));
        }
      });

      test('sends sixteen checks at a time and shows links as they land', () {
        final paths = [for (var i = 0; i < 40; i++) 'lib/file$i.txt'];
        var outstanding = 0;
        var most = 0;
        withScreen(
          paths,
          (_, _) {
            outstanding++;
            if (outstanding > most) most = outstanding;
            return Future.delayed(const Duration(milliseconds: 200), () {
              outstanding--;
              return SftpFileAttrs();
            });
          },
          (async, verifier, sftp, refreshes) {
            int links() =>
                paths.where(verifier.isInteractiveTerminalFilePath).length;
            async.elapse(const Duration(milliseconds: 255));
            expect(links(), 16);
            async.elapse(const Duration(milliseconds: 200));
            expect(links(), 32);
            async.elapse(const Duration(milliseconds: 200));
            expect(links(), 40);
            expect(most, 16);
            // One refresh as each group of replies starts and one at its end,
            // not one for each path.
            expect(refreshes.length, lessThanOrEqualTo(6));
            verify(() => sftp.stat(any())).called(40);
          },
        );
      });

      test('paths queued while a batch runs use the free slots', () {
        withScreen(
          ['lib/slow.txt'],
          (_, path) => path.endsWith('slow.txt')
              ? Completer<SftpFileAttrs>().future
              : Future.value(SftpFileAttrs()),
          (async, verifier, _, _) {
            async.elapse(const Duration(milliseconds: 75));
            verifier.primeTerminalFilePathVerification('lib/next.txt');
            async.flushMicrotasks();
            expect(
              verifier.isInteractiveTerminalFilePath('lib/next.txt'),
              isTrue,
            );
          },
        );
      });

      test('a server that needs a second for each stat does not time out', () {
        final paths = [for (var i = 0; i < 20; i++) 'lib/file$i.txt'];
        var free = Duration.zero;
        withScreen(
          paths,
          (async, _) {
            final start = async.elapsed > free ? async.elapsed : free;
            free = start + const Duration(seconds: 1);
            return Future.delayed(free - async.elapsed, SftpFileAttrs.new);
          },
          (async, verifier, sftp, _) {
            async.elapse(const Duration(seconds: 21));
            expect(paths.every(verifier.isInteractiveTerminalFilePath), isTrue);
            verifyNever(sftp.close);
          },
        );
      });

      test('a connection lost halfway keeps the links found so far', () {
        final paths = [for (var i = 0; i < 40; i++) 'lib/file$i.txt'];
        var sent = 0;
        withScreen(
          paths,
          (_, _) => ++sent <= 16
              ? Future.delayed(
                  const Duration(milliseconds: 100),
                  SftpFileAttrs.new,
                )
              : Future.delayed(
                  const Duration(milliseconds: 100),
                  // ignore: only_throw_errors
                  () => throw SftpAbortError('SFTP channel closed'),
                ),
          (async, verifier, sftp, _) {
            async.elapse(const Duration(seconds: 1));
            expect(
              paths.where(verifier.isInteractiveTerminalFilePath).length,
              16,
            );
            verify(sftp.close).called(1);
            // Nothing is sent again while the channel backs off, and a path
            // that got no answer is not taken for a missing one.
            expect(sent, 32);
            async.elapse(const Duration(seconds: 8));
            expect(sent, 32);
          },
        );
      });

      test('five seconds without a reply count from the last reply', () {
        withScreen(
          ['lib/early.txt', 'lib/silent.txt'],
          (_, path) => path.endsWith('early.txt')
              ? Future.delayed(
                  const Duration(milliseconds: 100),
                  SftpFileAttrs.new,
                )
              : Completer<SftpFileAttrs>().future,
          (async, verifier, sftp, _) {
            // Checks start at 50 ms, so the last reply is at 150 ms.
            async.elapse(const Duration(milliseconds: 5140));
            verifyNever(sftp.close);
            async.elapse(const Duration(milliseconds: 20));
            verify(sftp.close).called(1);
          },
        );
      });

      test('a check that is never answered ends while others are', () {
        withScreen(
          ['lib/silent.txt'],
          (_, path) => path.endsWith('silent.txt')
              ? Completer<SftpFileAttrs>().future
              : Future.delayed(
                  const Duration(milliseconds: 100),
                  SftpFileAttrs.new,
                ),
          (async, verifier, sftp, _) {
            for (var second = 0; second < 20; second++) {
              verifier.primeTerminalFilePathVerification('lib/$second.txt');
              async.elapse(const Duration(seconds: 1));
            }
            verifyNever(sftp.close);
            async.elapse(const Duration(milliseconds: 100));
            verify(sftp.close).called(1);
          },
        );
      });

      test('paths queued after the client was dropped are still checked', () {
        withScreen(
          ['lib/slow.txt'],
          (_, path) => Future.delayed(
            Duration(milliseconds: path.endsWith('slow.txt') ? 1000 : 100),
            SftpFileAttrs.new,
          ),
          (async, verifier, _, _) {
            async.elapse(const Duration(milliseconds: 200));
            verifier
              ..disposeTerminalPathVerificationSftp()
              ..primeTerminalFilePathVerification('lib/later.txt');
            async.elapse(const Duration(seconds: 2));
            expect(
              verifier.isInteractiveTerminalFilePath('lib/later.txt'),
              isTrue,
            );
          },
        );
      });

      test('short batches share one refresh limit and lose no result', () {
        withScreen(['lib/first.txt'], (_, _) async => SftpFileAttrs(), (
          async,
          verifier,
          _,
          refreshes,
        ) {
          // Each path is a batch of its own, one every 60 ms.
          for (var i = 0; i < 20; i++) {
            async.elapse(const Duration(milliseconds: 60));
            verifier.primeTerminalFilePathVerification('lib/later$i.txt');
          }
          async.elapse(const Duration(milliseconds: 50));
          final lastResult = async.elapsed;
          expect(
            verifier.isInteractiveTerminalFilePath('lib/later19.txt'),
            isTrue,
          );
          async.elapse(const Duration(seconds: 1));
          for (var i = 1; i < refreshes.length; i++) {
            expect(
              refreshes[i] - refreshes[i - 1],
              greaterThanOrEqualTo(const Duration(milliseconds: 100)),
            );
          }
          expect(refreshes.length, greaterThan(5));
          expect(refreshes.last, greaterThanOrEqualTo(lastResult));
        });
      });

      for (final gap in [0, 1, 40]) {
        test('results are shown when a check fails $gap ms after them', () {
          final sent = <String>[];
          withScreen(
            ['lib/a.txt', 'lib/b.txt', 'lib/broken.txt'],
            (_, path) {
              sent.add(path);
              final failsAt = 60 + gap;
              return Future.delayed(
                Duration(
                  milliseconds: path.endsWith('a.txt')
                      ? 20
                      : path.endsWith('b.txt')
                      ? 60
                      : failsAt,
                ),
                () {
                  if (path.endsWith('broken.txt')) {
                    // ignore: only_throw_errors
                    throw SftpAbortError('SFTP channel closed');
                  }
                  return SftpFileAttrs();
                },
              );
            },
            (async, verifier, sftp, refreshes) {
              // The second result lands in the cooldown after the first.
              async.elapse(const Duration(milliseconds: 111));
              expect(refreshes, hasLength(1));
              async.elapse(const Duration(seconds: 1));
              expect(refreshes, hasLength(2));
              expect(
                verifier.isInteractiveTerminalFilePath('lib/b.txt'),
                isTrue,
              );
              verify(sftp.close).called(1);
              // That refresh brings the broken check back once, after the
              // backoff. It finds nothing new, so there is no other refresh.
              async.elapse(const Duration(seconds: 8));
              expect(sent, hasLength(3));
              async.elapse(const Duration(minutes: 1));
              expect(sent, hasLength(4));
              expect(refreshes, hasLength(2));
            },
          );
        });
      }

      test('output just after a failure is checked once the backoff ends', () {
        var broken = true;
        withScreen(
          ['lib/a.txt'],
          (_, path) => Future.delayed(const Duration(milliseconds: 20), () {
            if (broken && path.endsWith('late.txt')) {
              // ignore: only_throw_errors
              throw SftpAbortError('SFTP channel closed');
            }
            return SftpFileAttrs();
          }),
          (async, verifier, sftp, _) {
            verifier.primeTerminalFilePathVerification('lib/late.txt');
            // Both replies are in and the refresh for the first is due.
            async.elapse(const Duration(milliseconds: 71));
            verify(sftp.close).called(1);
            broken = false;
            verifier.primeTerminalFilePathVerification('lib/late.txt');
            async.elapse(const Duration(seconds: 9));
            expect(
              verifier.interactiveTerminalFilePathCandidate('lib/late.txt'),
              isNull,
            );
            async.elapse(const Duration(seconds: 2));
            expect(
              verifier.interactiveTerminalFilePathCandidate('lib/late.txt'),
              'lib/late.txt',
            );
          },
        );
      });

      test('results of a directory that was left are not shown', () {
        withScreen(['lib/a.txt'], (_, _) async => SftpFileAttrs(), (
          async,
          verifier,
          _,
          refreshes,
        ) {
          async.elapse(const Duration(milliseconds: 55));
          expect(verifier.isInteractiveTerminalFilePath('lib/a.txt'), isTrue);
          verifier.resetVerifiedTerminalPathCache();
          async.elapse(const Duration(seconds: 1));
          expect(refreshes, isEmpty);
        });
      });

      test('a screen of 200 paths is checked once', () {
        final paths = [for (var i = 0; i < 200; i++) 'src/dir$i/file.txt'];
        var sent = 0;
        withScreen(
          paths,
          (_, path) async {
            sent++;
            if (path.endsWith('.txt')) {
              // ignore: only_throw_errors
              throw missing();
            }
            return SftpFileAttrs();
          },
          (async, verifier, _, _) {
            async.elapse(const Duration(seconds: 1));
            expect(paths.every(verifier.isInteractiveTerminalFilePath), isTrue);
            expect(sent, 400);
            async.elapse(const Duration(minutes: 1));
            expect(sent, 400);
          },
        );
      });

      test('home paths share one home lookup', () {
        var lookups = 0;
        withScreen(
          ['~/lib/a.txt', '~/lib/b.txt', '~/lib/c.txt'],
          (_, path) async {
            expect(path, startsWith('/home/user/lib/'));
            return SftpFileAttrs();
          },
          (async, verifier, sftp, _) {
            async.elapse(const Duration(seconds: 1));
            expect(lookups, 1);
            verify(() => sftp.stat(any())).called(3);
          },
          home: () {
            lookups++;
            return Future.delayed(
              const Duration(milliseconds: 50),
              () => '/home/user',
            );
          },
        );
      });

      test('replies in any order link the longest part that exists', () {
        final random = Random(11);
        for (var round = 0; round < 40; round++) {
          String name() => 'd${random.nextInt(4)}';
          final paths = {
            for (var i = 0; i < 60; i++)
              '${name()}/${name()}/${name()}/f${random.nextInt(30)}.txt',
          }.toList();
          final present = <String, bool>{};
          bool exists(String path) =>
              present.putIfAbsent(path, () => random.nextInt(3) != 0);
          withScreen(
            paths,
            (_, path) =>
                Future.delayed(Duration(milliseconds: random.nextInt(300)), () {
                  if (exists(path)) return SftpFileAttrs();
                  // ignore: only_throw_errors
                  throw missing();
                }),
            (async, verifier, _, _) {
              async.elapse(const Duration(seconds: 30));
              for (final path in paths) {
                expect(
                  verifier.interactiveTerminalFilePathCandidate(path),
                  resolveTerminalFilePathExistenceCandidates(path)
                      .where((candidate) => exists('/project/$candidate'))
                      .firstOrNull,
                );
              }
            },
          );
        }
      });
    });
  });
}
