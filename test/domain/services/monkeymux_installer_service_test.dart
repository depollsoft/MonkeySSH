import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore_for_file: public_member_api_docs

import 'package:archive/archive.dart' show XZEncoder;
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';

class _FakeAssetBundle extends CachingAssetBundle {
  _FakeAssetBundle(this.assets);

  final Map<String, Uint8List> assets;
  final loads = <String>[];
  Future<void>? loadGate;

  @override
  Future<ByteData> load(String key) async {
    loads.add(key);
    await loadGate;
    final bytes = assets[key];
    if (bytes == null) {
      throw StateError('Missing test asset: $key');
    }
    return ByteData.sublistView(bytes);
  }
}

class _FakeRemoteFileService extends RemoteFileService {
  _FakeRemoteFileService({
    this.homeDirectory = '/home/proof',
    this.writeUploads = false,
    this.uploadError,
  });

  final String homeDirectory;
  final bool writeUploads;
  final Exception? uploadError;

  /// When set, the upload pauses here after reporting half its bytes.
  Future<void>? midUploadPause;
  Uint8List? uploadedBytes;
  String? uploadedPath;
  bool uploaded = false;
  int uploadCount = 0;

  @override
  Future<String> resolveInitialDirectory(SftpClient sftp) async =>
      homeDirectory;

  @override
  Future<void> ensureDirectoryExists(
    SftpClient sftp,
    String remotePath, {
    SftpFileMode? mode,
  }) async {}

  @override
  Future<void> uploadBytes({
    required SftpClient sftp,
    required String remotePath,
    required Uint8List bytes,
    bool applyPrivateMode = true,
    bool expectNew = false,
    void Function()? beforeWrite,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) async {
    beforeWrite?.call();
    uploadCount++;
    uploadedPath = remotePath;
    await onProgress?.call(bytes.length ~/ 2);
    await midUploadPause;
    final uploadError = this.uploadError;
    if (uploadError != null) {
      throw uploadError;
    }
    await onProgress?.call(bytes.length);
    uploaded = true;
    uploadedBytes = bytes;
    if (writeUploads) {
      final file = File(remotePath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }
  }

  @override
  Future<void> uploadStream({
    required SftpClient sftp,
    required String remotePath,
    required Stream<List<int>> stream,
    bool applyPrivateMode = true,
    bool createOnly = false,
    ({int? owner})? staging,
    SftpFileAttrs? replacing,
    bool expectNew = false,
    void Function()? beforeWrite,
    void Function(Object? error)? onCleanupFailed,
    FutureOr<void> Function(int uploadedBytes)? onProgress,
  }) async {
    uploadCount++;
    uploadedPath = remotePath;
    final received = BytesBuilder();
    await for (final piece in stream) {
      beforeWrite?.call();
      received.add(piece);
      await onProgress?.call(received.length);
      if (uploadError case final error?) throw error;
      await midUploadPause;
    }
    uploaded = true;
    uploadedBytes = received.takeBytes();
  }
}

/// Connects with an old helper, as a user who agreed to update it later.
Future<MonkeyMuxInstallation> _connectWithOldHelper(_InstallHarness harness) =>
    harness.installer.ensureInstalled(
      harness.session,
      confirmInstall: (_) async => false,
      reuseInstallation: () => const MonkeyMuxInstallation(
        executablePath: '/home/proof/.monkeyssh/bin/monkeymux/9.9.8/monkeymux',
        platform: 'darwin-arm64',
        version: '9.9.8',
      ),
    );

void main() {
  for (final windows in [false, true]) {
    for (final opens in [false, true]) {
      testWidgets(
        'installer ${windows ? 'raw' : 'marked'} probe bounds ${opens ? 'busy output' : 'opening'}',
        (tester) async {
          final harness = _InstallHarness();
          when(() => harness.client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.6',
          );
          final opening = Completer<SSHSession>();
          final channel = MockSessionWithChannel();
          final stdout = StreamController<Uint8List>();
          when(() => channel.stdout).thenAnswer((_) => stdout.stream);
          when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
          when(
            () => harness.client.execute(any(), pty: any(named: 'pty')),
          ).thenAnswer((_) => opens ? Future.value(channel) : opening.future);
          final result = expectLater(
            harness.installer.probePlatform(harness.session),
            throwsA(
              windows
                  ? isA<MonkeyMuxInstallException>()
                  : isA<TimeoutException>(),
            ),
          );
          await tester.pump();
          var nextRan = false;
          final next = harness.session.runQueuedExec(() async {
            nextRan = true;
          }, priority: SshExecPriority.low);
          expect(
            pendingQueuedSshExecCountForTesting(harness.session.connectionId),
            1,
          );
          for (var second = 0; second < 21; second++) {
            if (opens) {
              stdout.add(Uint8List.fromList(utf8.encode('unrelated output\n')));
            }
            await tester.pump(const Duration(seconds: 1));
          }
          expect(nextRan, isTrue);
          await result;
          await next;
          if (!opens) {
            opening.complete(channel);
            await tester.pump();
          } else {
            expect(stdout.hasListener, isFalse);
          }
          // Timed-out or abandoned probes destroy the channel (sending
          // CHANNEL_CLOSE rather than only EOF) so sshd releases the slot.
          verify(channel.channel.destroy).called(1);
          verify(() => harness.client.execute(any(), pty: any(named: 'pty')))
              .called(1);
          stdout.close().ignore();
        },
      );
    }
  }

  for (final windows in [false, true]) {
    test(
      'revocation during helper upload removes only the staging file (windows=$windows)',
      () async {
        final harness = _InstallHarness(
          windows: windows,
          remote: windows
              ? _FakeRemoteFileService(homeDirectory: '/C:/Users/proof')
              : null,
        );
        if (windows) {
          when(() => harness.client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((invocation) async {
                final command = invocation.positionalArguments.single as String;
                harness.commands.add(command);
                return _execSession(
                  _windowsOutputForCommand(
                    command,
                    expectedSha: harness.digest,
                    remoteFileService: harness.remote,
                  ),
                );
              });
        }
        final gate = Completer<void>();
        harness.remote.midUploadPause = gate.future;
        var current = true;
        final install = harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: (request) async {
            request.bindApproval!(() => current);
            return true;
          },
        );
        await _waitUntil(() => harness.remote.uploadCount == 1);
        current = false;
        gate.complete();
        await expectLater(
          install,
          throwsA(isA<MonkeyMuxInstallDeclinedException>()),
        );
        final removed = verify(() => harness.sftp.remove(captureAny()))
            .captured;
        expect(removed, [harness.remote.uploadedPath]);
        expect(harness.remote.uploadedPath, endsWith('.tmp'));
        verifyNever(() => harness.sftp.rename(any(), any()));
        expect(
          harness.commands.any((command) => command.contains('mv -f')),
          isFalse,
        );
      },
    );
  }

  for (final revoke in [true, false]) {
    test(
      'Windows share publishes with one guarded operation (revoke=$revoke)',
      () async {
        final h = _InstallHarness(
          windows: true,
          remote: _FakeRemoteFileService(homeDirectory: '/C:/Users/proof’s'),
        );
        var valid = true;
        final published = <String>[];
        final maintenance = <String>[];
        when(() => h.client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((call) async {
              final cmd = call.positionalArguments.single as String;
              if (revoke && cmd.contains('certutil') && h.remote.uploaded) {
                valid = false;
              }
              return _execSession(
                _windowsOutputForCommand(
                  cmd,
                  expectedSha: h.digest,
                  remoteFileService: h.remote,
                ),
              );
            });
        when(
          () => h.client.execute(
            any(),
            pty: any(named: 'pty'),
            cancelled: any(named: 'cancelled', that: isNotNull),
          ),
        ).thenAnswer((call) async {
          final cancelled = call.namedArguments[#cancelled] as bool Function();
          expect(cancelled(), isFalse);
          final script = decodeEncodedPowerShell(
            call.positionalArguments.single as String,
          );
          if (!script.contains('MONKEYMUX_PUBLISHED')) {
            maintenance.add(script);
            return _execSession('MONKEYMUX_LAUNCHER_MANAGED');
          }
          published.add(script);
          return _execSession('MONKEYMUX_PUBLISHED\r\n');
        });
        final install = h.installer.ensureInstalled(
          h.session,
          confirmInstall: (request) async {
            request.bindApproval!(() => valid);
            return true;
          },
        );
        if (revoke) {
          await expectLater(
            install,
            throwsA(isA<MonkeyMuxInstallDeclinedException>()),
          );
          expect(published, isEmpty);
          verify(() => h.sftp.remove(h.remote.uploadedPath!)).called(1);
        } else {
          await install;
          expect(published.single, contains('[System.IO.File]::Replace'));
          expect(published.single, contains('[NullString]::Value'));
          expect(published.single, contains('[System.IO.File]::Move'));
          expect(published.single, isNot(contains('Remove-Item')));
          await pumpEventQueue();
          expect(maintenance, hasLength(2));
          expect(maintenance.first, contains('MONKEYMUX_LAUNCHER_MANAGED'));
          expect(maintenance.last, contains('MONKEYMUX_CLEANUP'));
        }
        verifyNever(() => h.sftp.remove(any(that: endsWith('monkeymux.exe'))));
        verifyNever(() => h.sftp.rename(any(), any()));
      },
    );
  }

  test(
    'Windows share replaces an existing helper without a backup under Windows PowerShell',
    () async {
      final dir = await Directory.systemTemp.createTemp('share-publish');
      addTearDown(() => dir.delete(recursive: true));
      final source = File('${dir.path}/verified.tmp')..writeAsStringSync('new');
      final target = File('${dir.path}/current.exe')..writeAsStringSync('old');
      final result = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        windowsHelperPublishScript(source.path, target.path),
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(target.readAsStringSync(), 'new');
      expect(source.existsSync(), isFalse);
      expect(dir.listSync(), hasLength(1));
    },
    skip: !Platform.isWindows,
    tags: ['windows-ci'],
  );

  test('revoking after Windows helper publish skips launcher changes and preserves the binary', () async {
    final h = _InstallHarness(
      windows: true,
      remote: _FakeRemoteFileService(homeDirectory: '/C:/Users/proof'),
    );
    var valid = true;
    final commands = <String>[];
    when(() => h.client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((call) async {
          final command = call.positionalArguments.single as String;
          commands.add(command);
          return _execSession(
            _windowsOutputForCommand(
              command,
              expectedSha: h.digest,
              remoteFileService: h.remote,
            ),
          );
        });
    when(
      () => h.client.execute(
        any(),
        pty: any(named: 'pty'),
        cancelled: any(named: 'cancelled', that: isNotNull),
      ),
    ).thenAnswer((call) async {
      commands.add(call.positionalArguments.single as String);
      valid = false;
      return _execSession('MONKEYMUX_PUBLISHED');
    });
    final installed = await h.installer.ensureInstalled(
      h.session,
      confirmInstall: (request) async {
        request.bindApproval!(() => valid);
        return true;
      },
    );
    await pumpEventQueue();
    expect(installed.installedDuringCall, isTrue);
    expect(
      commands.where((cmd) => cmd.startsWith('powershell ')),
      hasLength(1),
    );
    verifyNever(() => h.sftp.remove(any()));
  });

  for (final shareOwns in [true, false]) {
    test(
      'revocation during helper loading applies only to the caller that approved (share=$shareOwns)',
      () async {
        final harness = _InstallHarness();
        final gate = Completer<void>();
        final confirmed = Completer<void>();
        var current = true;
        harness.bundle.loadGate = gate.future;
        final install = harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: (request) async {
            if (shareOwns) request.bindApproval!(() => current);
            confirmed.complete();
            return true;
          },
        );
        await confirmed.future.timeout(const Duration(seconds: 4));
        final joined = harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: (_) async => fail('Do not prompt twice'),
        );
        await pumpEventQueue();
        current = false;
        gate.complete();
        if (shareOwns) {
          await Future.wait([
            for (final pending in [install, joined])
              expectLater(
                pending,
                throwsA(isA<MonkeyMuxInstallDeclinedException>()),
              ),
          ]);
          expect(harness.remote.uploadCount, 0);
        } else {
          await Future.wait([install, joined]);
          expect(harness.remote.uploadCount, 1);
        }
      },
    );
  }

  test(
    'confirmable install replaces in-flight probe that cannot prompt',
    () async {
      final harness = _InstallHarness();
      final installer = harness.installer;
      final client = harness.client;
      final sftp = harness.sftp;
      final session = harness.session;
      final firstSftpMayContinue = Completer<void>();
      final acceptedConfirmations = <bool>[];
      final confirmationMayFinish = Completer<void>();
      final supersededProbeReachedShaCheck = Completer<void>();
      var sftpOpenCount = 0;
      when(sftp.close).thenAnswer((_) async {});
      when(client.sftp).thenAnswer((_) {
        sftpOpenCount += 1;
        if (sftpOpenCount == 1) {
          return firstSftpMayContinue.future.then((_) => sftp);
        }
        return Future<SftpClient>.value(sftp);
      });
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            if (acceptedConfirmations.isNotEmpty &&
                !supersededProbeReachedShaCheck.isCompleted &&
                (command.contains('sha256sum') ||
                    command.contains('shasum -a 256'))) {
              supersededProbeReachedShaCheck.complete();
            }
            return _execSession(
              _outputForCommand(
                command,
                expectedSha: harness.digest,
                remoteFileService: harness.remote,
              ),
            );
          });

      final probeOnlyInstall = installer.ensureInstalled(session);
      MonkeyMuxInstallation? probeOnlyInstallation;
      Object? probeOnlyError;
      final observedProbeOnlyInstall = probeOnlyInstall.then<void>(
        (installation) => probeOnlyInstallation = installation,
        onError: (Object error) => probeOnlyError = error,
      );
      await _waitUntil(() => sftpOpenCount == 1);

      final confirmableInstall = installer.ensureInstalled(
        session,
        priority: SshExecPriority.normal,
        confirmInstall: (request) async {
          acceptedConfirmations.add(true);
          await confirmationMayFinish.future;
          return true;
        },
      );
      await _waitUntil(() => acceptedConfirmations.length == 1);

      firstSftpMayContinue.complete();
      await supersededProbeReachedShaCheck.future.timeout(
        const Duration(seconds: 2),
      );
      expect(probeOnlyInstallation, isNull);
      expect(probeOnlyError, isNull);

      confirmationMayFinish.complete();

      final installation = await confirmableInstall.timeout(
        const Duration(seconds: 2),
      );
      expect(installation.version, '9.9.9');
      expect(installation.installedDuringCall, isTrue);
      expect(acceptedConfirmations, <bool>[true]);
      expect(sftpOpenCount, 2);

      await observedProbeOnlyInstall.timeout(const Duration(seconds: 2));
      expect(probeOnlyError, isNull);
      expect(probeOnlyInstallation?.version, '9.9.9');
    },
  );

  for (final scenario in [
    (
      name: 'reused helper is not marked as installed during the call',
      launcherFails: false,
      corrupt: false,
    ),
    (
      name: 'launcher failure does not block a verified helper',
      launcherFails: true,
      corrupt: false,
    ),
    (
      name: 'fresh install rejects a bundled checksum mismatch before upload',
      launcherFails: false,
      corrupt: true,
    ),
  ]) {
    test(scenario.name, () async {
      final harness = _InstallHarness(
        remote: _FakeRemoteFileService()..uploaded = !scenario.corrupt,
        assets: scenario.corrupt
            ? {
                'assets/test/monkeymux': Uint8List.fromList([0]),
              }
            : {},
      );
      final installer = harness.installer;
      final session = harness.session;
      final client = harness.client;
      final sftp = harness.sftp;
      final remoteFileService = harness.remote;
      final commands = harness.commands;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            commands.add(command);
            if (scenario.launcherFails && command.contains(' mac-launcher')) {
              throw StateError('launcher directory is read-only');
            }
            return _execSession(
              _outputForCommand(
                command,
                expectedSha: harness.digest,
                remoteFileService: remoteFileService,
              ),
            );
          });

      if (scenario.corrupt) {
        await expectLater(
          installer.ensureInstalled(session, confirmInstall: (_) async => true),
          throwsA(
            isA<MonkeyMuxInstallException>().having(
              (error) => error.message,
              'message',
              'Bundled MonkeyMux checksum does not match the manifest.',
            ),
          ),
        );
        expect(remoteFileService.uploadCount, 0);
        verify(sftp.close).called(1);
        return;
      }
      final installation = await installer.ensureInstalled(session);

      expect(installation.version, '9.9.9');
      expect(installation.installedDuringCall, isFalse);
      expect(remoteFileService.uploadCount, 0);
      // A reused helper refreshes its launcher in the background.
      await _waitUntil(
        () => commands.any((command) => command.contains(' mac-launcher')),
      );
      expect(
        commands,
        contains(
          allOf(
            contains(' mac-launcher'),
            isNot(contains('ln -s')),
            contains('.monkeyssh/bin/monkeymux/'),
          ),
        ),
      );
    });
  }

  for (final reused in [true, false]) {
    test(
      'cleanup cannot block or fail a verified helper, reuse=$reused',
      () async {
        final harness = _InstallHarness();
        harness.remote.uploaded = reused;
        final started = Completer<void>();
        final cleanup = Completer<SSHSession>();
        when(() => harness.client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              harness.commands.add(command);
              if (command.endsWith(' prune-builds')) {
                started.complete();
                return cleanup.future;
              }
              return _execSession(
                _outputForCommand(
                  command,
                  expectedSha: harness.digest,
                  remoteFileService: harness.remote,
                ),
              );
            });
        final install = harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: (_) async => true,
        );
        await started.future.timeout(const Duration(seconds: 3));
        final result = await install.timeout(const Duration(seconds: 1));
        expect(result.installedDuringCall, !reused);
        cleanup.completeError(const SocketException('disconnected'));
        await Future<void>.delayed(Duration.zero);
        expect(
          await harness.installer.ensureInstalled(harness.session),
          same(result),
        );
        expect(
          harness.commands.where((c) => c.endsWith(' prune-builds')),
          hasLength(1),
        );
      },
    );
  }

  for (final windows in [false, true]) {
    group('launcher refresh (windows=$windows)', () {
      late _InstallHarness harness;
      late Completer<SSHSession> launcher;

      bool isLauncher(String command) => windows
          ? command.startsWith('powershell ') &&
                decodeEncodedPowerShell(command)
                    .contains('MONKEYMUX_LAUNCHER_MANAGED')
          : command.contains(' mac-launcher');
      bool isCleanup(String command) => windows
          ? command.startsWith('powershell ') &&
                decodeEncodedPowerShell(command).contains('MONKEYMUX_CLEANUP')
          : command.endsWith(' prune-builds');

      setUp(() {
        harness = _InstallHarness(
          windows: windows,
          remote: windows
              ? _FakeRemoteFileService(homeDirectory: '/C:/Users/proof')
              : null,
        );
        launcher = Completer<SSHSession>();
        when(() => harness.sftp.rename(any(), any())).thenAnswer((_) async {});
        when(
          () => harness.client.execute(any(), pty: any(named: 'pty')),
        ).thenAnswer((invocation) {
          final command = invocation.positionalArguments.single as String;
          harness.commands.add(command);
          if (isLauncher(command)) return launcher.future;
          final output = windows ? _windowsOutputForCommand : _outputForCommand;
          return Future.value(
            _execSession(
              output(
                command,
                expectedSha: harness.digest,
                remoteFileService: harness.remote,
              ),
            ),
          );
        });
      });

      SSHSession launcherSucceeded() => _execSession(
        windows ? 'MONKEYMUX_LAUNCHER_MANAGED\r\n' : _markedOutput(''),
      );

      test('does not hold up a reused helper; cleanup follows it', () async {
        harness.remote.uploaded = true;
        final installation = await harness.installer
            .ensureInstalled(harness.session, priority: SshExecPriority.normal)
            .timeout(const Duration(seconds: 2));
        expect(installation.installedDuringCall, isFalse);
        await _waitUntil(() => harness.commands.any(isLauncher));

        // The refresh takes the low-priority slot, so attach still has one.
        final normal = harness.session.runQueuedExec(() async => 'ran');
        expect(await normal.timeout(const Duration(seconds: 2)), 'ran');
        var lowRan = false;
        final low = harness.session.runQueuedExec(() async {
          lowRan = true;
        }, priority: SshExecPriority.low);
        await pumpEventQueue();
        expect(lowRan, isFalse);
        expect(harness.commands.where(isCleanup), isEmpty);

        launcher.complete(launcherSucceeded());
        await _waitUntil(() => harness.commands.any(isCleanup));
        expect(harness.commands.where(isLauncher), hasLength(1));
        expect(harness.commands.where(isCleanup), hasLength(1));
        await low;
      });

      test('a disconnect during it raises nothing and skips cleanup', () async {
        harness.remote.uploaded = true;
        await harness.installer
            .ensureInstalled(harness.session)
            .timeout(const Duration(seconds: 2));
        await _waitUntil(() => harness.commands.any(isLauncher));
        harness.installer.clearCache(harness.session.connectionId);
        launcher.completeError(const SocketException('disconnected'));
        await pumpEventQueue();
        expect(harness.commands.where(isCleanup), isEmpty);
        expect(
          activeQueuedSshExecCountForTesting(harness.session.connectionId),
          0,
        );
      });

      test('still completes before a fresh install does', () async {
        var completed = false;
        final install = harness.installer
            .ensureInstalled(harness.session, confirmInstall: (_) async => true)
            .whenComplete(() => completed = true);
        await _waitUntil(() => harness.commands.any(isLauncher));
        await pumpEventQueue();
        expect(completed, isFalse);
        launcher.complete(launcherSucceeded());
        expect((await install).installedDuringCall, isTrue);
      });
    });
  }

  for (final confirmation in ['missing', 'declined', 'accepted']) {
    test('loads the bundle only after confirmation is $confirmation', () async {
      final harness = _InstallHarness();
      final install = harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: confirmation == 'missing'
            ? null
            : (_) async {
                expect(harness.bundle.loads, isEmpty);
                return confirmation == 'accepted';
              },
      );
      if (confirmation == 'accepted') {
        await install;
        expect(harness.bundle.loads, hasLength(1));
        expect(harness.remote.uploadedBytes, harness.binary);
        // Probe, checksum, finalization, launcher and one background cleanup.
        await _waitUntil(() => harness.commands.length >= 5);
        expect(harness.commands, hasLength(5));
        expect(harness.commands.last, endsWith(' prune-builds'));
        expect(
          harness.commands.where((command) => command.contains('mv -f')),
          hasLength(1),
        );
      } else {
        await expectLater(
          install,
          throwsA(
            confirmation == 'missing'
                ? isA<MonkeyMuxInstallConfirmationRequiredException>()
                : isA<MonkeyMuxInstallDeclinedException>(),
          ),
        );
        expect(harness.bundle.loads, isEmpty);
        expect(harness.remote.uploadCount, 0);
      }
    });
  }

  test('deferring an update reuses and caches the installed helper', () async {
    final harness = _InstallHarness();
    const existing = MonkeyMuxInstallation(
      executablePath:
          '/home/proof/.monkeyssh/bin/monkeymux/9.9.8/darwin-arm64/monkeymux',
      platform: 'darwin-arm64',
      version: '9.9.8',
    );
    final reported = <Map<int, MonkeyMuxInstallProgress>>[];
    void recordProgress() =>
        reported.add(harness.installer.uploadProgress.value);
    harness.installer.uploadProgress.addListener(recordProgress);
    addTearDown(
      () => harness.installer.uploadProgress.removeListener(recordProgress),
    );
    final confirmation = Completer<bool>();
    final install = harness.installer.ensureInstalled(
      harness.session,
      confirmInstall: (_) => confirmation.future,
      reuseInstallation: () => existing,
    );
    await _waitUntil(() => harness.commands.length == 2);
    final passiveInstall = harness.installer.ensureInstalled(harness.session);
    confirmation.complete(false);

    expect(await install, same(existing));
    expect(await passiveInstall, same(existing));
    expect(
      await harness.installer.ensureInstalled(harness.session),
      same(existing),
    );
    expect(harness.bundle.loads, isEmpty);
    expect(harness.remote.uploadCount, 0);
    expect(reported, isEmpty);
    // Reusing the helper must not change the managed launcher either.
    expect(harness.commands, hasLength(2));
    verify(harness.sftp.close).called(1);
  });

  test('a background update leaves the connection on the old helper', () async {
    final harness = _InstallHarness(binaryBytes: Uint8List(300 * 1024));
    final connectionId = harness.session.connectionId;
    final old = await _connectWithOldHelper(harness);
    harness.commands.clear();

    expect(await harness.installer.updateInBackground(harness.session), isTrue);

    expect(harness.remote.uploadedBytes, harness.binary);
    expect(harness.installer.readyUpdates.value[connectionId], '9.9.9');
    expect(harness.installer.uploadProgress.value, isEmpty);
    expect(await harness.installer.ensureInstalled(harness.session), same(old));
    // The launcher follows at the connection that runs the new helper.
    expect(harness.commands.where((c) => c.contains('.local/bin')), isEmpty);
    expect(harness.commands.where((c) => c.contains('prune-builds')), isEmpty);

    harness.installer.dismissReadyUpdate(connectionId);
    expect(harness.installer.readyUpdates.value, isEmpty);
  });

  test(
    'a background update uploads nothing another device installed',
    () async {
      final harness = _InstallHarness();
      await _connectWithOldHelper(harness);
      harness.remote.uploaded = true;

      expect(
        await harness.installer.updateInBackground(harness.session),
        isTrue,
      );

      expect(harness.remote.uploadCount, 0);
      expect(
        harness.installer.readyUpdates.value[harness.session.connectionId],
        '9.9.9',
      );
    },
  );

  test('workspaces on one login upload an update once', () async {
    final harness = _InstallHarness(binaryBytes: Uint8List(300 * 1024));
    await _connectWithOldHelper(harness);
    final first = harness.session;
    final second = SshSession(
      connectionId: _InstallHarness._nextConnectionId++,
      hostId: first.hostId,
      client: first.client,
      config: first.config,
    );
    addTearDown(() => harness.installer.clearCache(second.connectionId));
    final paused = Completer<void>();
    harness.remote.midUploadPause = paused.future;

    final updates = [
      harness.installer.updateInBackground(first),
      harness.installer.updateInBackground(second),
    ];
    await _waitUntil(() => harness.installer.uploadProgress.value.isNotEmpty);
    paused.complete();

    expect(await Future.wait(updates), [true, true]);
    expect(harness.remote.uploadCount, 1);
    expect(harness.installer.readyUpdates.value.keys, [
      first.connectionId,
      second.connectionId,
    ]);
  });

  test('a lost connection ends a background update quietly', () async {
    final harness = _InstallHarness(binaryBytes: Uint8List(300 * 1024));
    await _connectWithOldHelper(harness);
    final paused = Completer<void>();
    harness.remote.midUploadPause = paused.future;
    final update = harness.installer.updateInBackground(harness.session);
    await _waitUntil(() => harness.installer.uploadProgress.value.isNotEmpty);

    harness.installer.clearCache(harness.session.connectionId);
    paused.complete();

    expect(await update, isTrue);
    expect(harness.remote.uploaded, isFalse);
    expect(harness.commands.where((c) => c.contains('mv -f')), isEmpty);
    expect(harness.installer.readyUpdates.value, isEmpty);
    expect(harness.installer.uploadProgress.value, isEmpty);
    expect(harness.installer.canUpdateInBackground(harness.session), isTrue);
  });

  test('a host that refuses a background update gets the next one before '
      'connecting', () async {
    final harness = _InstallHarness(
      hostId: 4711,
      remote: _FakeRemoteFileService(
        uploadError: const SocketException('no more channels'),
      ),
    );
    await _connectWithOldHelper(harness);
    expect(harness.installer.canUpdateInBackground(harness.session), isTrue);

    expect(
      await harness.installer.updateInBackground(harness.session),
      isFalse,
    );

    expect(harness.installer.readyUpdates.value, isEmpty);
    expect(harness.installer.canUpdateInBackground(harness.session), isFalse);
  });

  for (final outcome in ['verified', 'upload-failure']) {
    test('reports helper upload progress until $outcome', () async {
      final harness = _InstallHarness(
        remote: _FakeRemoteFileService(
          uploadError: outcome == 'upload-failure'
              ? const SocketException('connection reset')
              : null,
        ),
      );
      final connectionId = harness.session.connectionId;
      final total = harness.binary.length;
      final reported = <MonkeyMuxInstallProgress?>[];
      void record() =>
          reported.add(harness.installer.uploadProgress.value[connectionId]);
      harness.installer.uploadProgress.addListener(record);
      addTearDown(
        () => harness.installer.uploadProgress.removeListener(record),
      );

      final install = harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: (_) async {
          expect(
            harness.installer.uploadProgress.value,
            isNot(contains(connectionId)),
          );
          return true;
        },
      );
      if (outcome == 'verified') {
        await install;
      } else {
        await expectLater(install, throwsA(isA<SocketException>()));
      }

      expect(reported, [
        MonkeyMuxInstallProgress(uploadedBytes: 0, totalBytes: total),
        MonkeyMuxInstallProgress(uploadedBytes: total ~/ 2, totalBytes: total),
        if (outcome == 'verified')
          MonkeyMuxInstallProgress(uploadedBytes: total, totalBytes: total),
        null,
      ]);
      expect(
        harness.installer.uploadProgress.value,
        isNot(contains(connectionId)),
      );
    });
  }

  test(
    'a superseded probe finishing mid-upload keeps the upload progress',
    () async {
      final harness = _InstallHarness();
      final connectionId = harness.session.connectionId;
      final total = harness.binary.length;
      final probeSftpMayOpen = Completer<void>();
      final uploadMayFinish = Completer<void>();
      harness.remote.midUploadPause = uploadMayFinish.future;
      var sftpOpenCount = 0;
      var sftpCloseCount = 0;
      when(harness.client.sftp).thenAnswer((_) {
        sftpOpenCount += 1;
        return sftpOpenCount == 1
            ? probeSftpMayOpen.future.then((_) => harness.sftp)
            : Future<SftpClient>.value(harness.sftp);
      });
      when(harness.sftp.close).thenAnswer((_) async => sftpCloseCount++);
      MonkeyMuxInstallProgress? progress() =>
          harness.installer.uploadProgress.value[connectionId];

      final probeOnlyInstall = harness.installer.ensureInstalled(
        harness.session,
      );
      await _waitUntil(() => sftpOpenCount == 1);
      final approvedInstall = harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: (_) async => true,
      );
      await _waitUntil(() => progress()?.uploadedBytes == total ~/ 2);

      // The probe finds no helper and fails while the approved call uploads.
      probeSftpMayOpen.complete();
      await _waitUntil(() => sftpCloseCount == 1);
      expect(
        progress(),
        MonkeyMuxInstallProgress(uploadedBytes: total ~/ 2, totalBytes: total),
      );

      uploadMayFinish.complete();
      final installation = await approvedInstall;
      expect(installation.installedDuringCall, isTrue);
      expect((await probeOnlyInstall).installedDuringCall, isTrue);
      expect(sftpCloseCount, 2);
      expect(progress(), isNull);
    },
  );

  test('reports no upload progress when the helper is reused', () async {
    final harness = _InstallHarness();
    harness.remote.uploaded = true;
    var notifications = 0;
    void record() => notifications++;
    harness.installer.uploadProgress.addListener(record);
    addTearDown(() => harness.installer.uploadProgress.removeListener(record));

    final installation = await harness.installer.ensureInstalled(
      harness.session,
      confirmInstall: (_) async => fail('reused helper needs no approval'),
    );

    expect(installation.installedDuringCall, isFalse);
    expect(notifications, 0);
  });

  for (final encoding in ['xz', 'invalid-xz', 'xz-mismatch', 'unknown']) {
    test('verifies bundled bytes in worker: $encoding', () async {
      final harness = _InstallHarness(encoding: encoding);
      final install = harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: (_) async => true,
      );
      if (encoding == 'xz') {
        await install;
        expect(harness.remote.uploadedBytes, harness.binary);
      } else {
        await expectLater(install, throwsA(isA<MonkeyMuxInstallException>()));
        expect(harness.remote.uploadCount, 0);
      }
    });
  }

  for (final arch in ['arm64', 'amd64']) {
    test(
      'Mac connection pins a build while the launcher stays stable on $arch',
      () async {
        final home = await Directory.systemTemp.createTemp("monkeymux 'mac' ");
        addTearDown(() => home.delete(recursive: true));
        final platform = 'darwin-$arch';
        final root = '${home.path}/.monkeyssh/bin/monkeymux';
        final current = File('$root/current/$platform/monkeymux');
        final launcherCommands = <String>[];

        // Exercise the real installer shell, substituting only codesign and the
        // helper's reply. The Go tests cover selection, promotion and locking.
        Future<MonkeyMuxInstallation> install(
          String version, {
          bool approve = true,
          bool signed = true,
          String selection = 'missing',
          bool trusted = true,
        }) async {
          final remote = _FakeRemoteFileService(
            homeDirectory: home.path,
            writeUploads: true,
          );
          final harness = _InstallHarness(
            remote: remote,
            version: version,
            darwinArch: arch,
            signed: signed,
            binaryText: signed
                ? '#!/bin/sh\n'
                      'case "\$1" in\n'
                      'mac-select) echo "\$SELECTION" ;;\n'
                      'mac-install) echo "\$2 \$3" ;;\n'
                      'esac\n# $version\n'
                : 'preview $version',
          );
          when(
            () => harness.client.execute(any(), pty: any(named: 'pty')),
          ).thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            if (command.contains('uname -s')) {
              return _execSession(
                _markedOutput(
                  'Darwin\n${arch == 'amd64' ? 'x86_64' : 'arm64'}\n',
                ),
              );
            }
            if (command.contains(' mac-launcher')) {
              launcherCommands.add(command);
              return _execSession(_markedOutput(''));
            }
            if (command.endsWith(' prune-builds')) return _execSession('');
            if (command.contains('mac-select') ||
                command.contains('mac-install')) {
              expect(command, contains('43AWMS3YJX'));
              expect(command, contains('xyz.depollsoft.monkeyssh.monkeymux'));
              expect(command, contains("'${harness.digest}' 1"));
            }
            final result = await Process.run(
              '/bin/sh',
              [
                '-c',
                command.replaceAll(
                  '/usr/bin/codesign',
                  trusted ? 'true' : 'false',
                ),
              ],
              environment: {'SELECTION': selection},
            );
            return _execSession(result.stdout as String);
          });
          final result = await harness.installer.ensureInstalled(
            harness.session,
            confirmInstall: (_) async => approve,
          );
          if (signed && result.installedDuringCall) {
            expect(
              result.executablePath,
              '$root/signed-$version-${harness.digest}/$platform/monkeymux',
            );
            await File(harness.remote.uploadedPath!).rename(current.path);
          }
          return result;
        }

        final fresh = await install('9.9.9');
        expect(fresh.installedDuringCall, isTrue);
        expect(launcherCommands.single, contains('signed-9.9.9-'));
        final digest = sha256.convert(await current.readAsBytes()).toString();
        final older = await install(
          '9.9.8',
          approve: false,
          selection: '9.9.9 $digest',
        );
        expect(older.installedDuringCall, isFalse);
        expect(older.executablePath, fresh.executablePath);
        expect(older.version, '9.9.9');
        for (final trusted in [true, false]) {
          await expectLater(
            install(
              '9.9.10',
              approve: false,
              trusted: trusted,
              selection: trusted ? 'missing' : '9.9.9 $digest',
            ),
            throwsA(isA<MonkeyMuxInstallDeclinedException>()),
          );
        }
        await expectLater(
          install('9.9.10', selection: '9.9.9 ../../wrong'),
          throwsA(isA<MonkeyMuxInstallException>()),
        );
        await expectLater(
          install('9.9.10', trusted: false),
          throwsA(isA<MonkeyMuxInstallException>()),
        );
        final preview = await install('9.9.8', signed: false);
        expect(preview.executablePath, '$root/9.9.8/$platform/monkeymux');
        expect(launcherCommands, hasLength(3));
        expect(launcherCommands[1], launcherCommands.first);
        expect(launcherCommands.last, contains('9.9.8/$platform/monkeymux'));

        // Once the launcher names current, mac-launcher has nothing to do and
        // must not take the install lock while a terminal attaches.
        final link = Link('${home.path}/.local/bin/monkeymux');
        await link.create(current.path, recursive: true);
        final linked = await install(
          '9.9.8',
          approve: false,
          selection: '9.9.9 $digest',
        );
        expect(linked.executablePath, fresh.executablePath);
        expect(linked.version, '9.9.9');
        expect(launcherCommands, hasLength(3));
        await link.update(preview.executablePath);
        await install('9.9.8', approve: false, selection: '9.9.9 $digest');
        expect(launcherCommands, hasLength(4));
        await link.update(current.path);
        await expectLater(
          install('9.9.10', approve: false),
          throwsA(isA<MonkeyMuxInstallDeclinedException>()),
        );
        expect(sha256.convert(await current.readAsBytes()).toString(), digest);
      },
      skip: Platform.isWindows,
    );
  }

  test(
    'installs and finds the helper when the login profile prints text',
    () async {
      final directory = await Directory.systemTemp.createTemp('monkeymux-test');
      addTearDown(() => directory.delete(recursive: true));
      final home = '${directory.path}/home';
      // It ends without a newline, as `echo -n` does.
      const noisyProfile =
          r"printf 'Welcome!\nLinux\nx86_64\n/root'; "
          r'uname() { [ "$1" = -s ] && echo Darwin || echo arm64; }; ';
      final harness = _InstallHarness(
        remote: _FakeRemoteFileService(homeDirectory: home, writeUploads: true),
      );
      when(() => harness.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            final result = await Process.run(
              '/bin/sh',
              ['-c', '$noisyProfile$command'],
              environment: {'HOME': home},
            );
            return _execSession(result.stdout as String);
          });
      Future<MonkeyMuxInstallation> ensure() => harness.installer
          .ensureInstalled(harness.session, confirmInstall: (_) async => true);

      final installed = await ensure();
      expect(installed.installedDuringCall, isTrue);
      expect(
        await File(installed.executablePath).readAsBytes(),
        harness.binary,
      );

      harness.installer.clearCache(harness.session.connectionId);
      final found = await ensure();
      expect(found.installedDuringCall, isFalse);
      expect(found.executablePath, installed.executablePath);
    },
    skip: Platform.isWindows,
  );

  for (final scenario in [
    'sha256sum',
    'shasum',
    'checksum-mismatch',
    'hash-failure',
    'chmod-failure',
    'rename-failure',
  ]) {
    test('POSIX finalization stops on failure: $scenario', () async {
      final directory = await Directory.systemTemp.createTemp('monkeymux-test');
      addTearDown(() => directory.delete(recursive: true));
      final remote = _FakeRemoteFileService(
        homeDirectory: "${directory.path}/home with 'quotes'",
        writeUploads: true,
      );
      final harness = _InstallHarness(remote: remote);
      final target = File(
        '${remote.homeDirectory}/.monkeyssh/bin/monkeymux/9.9.9/'
        'darwin-arm64/monkeymux',
      );
      await target.parent.create(recursive: true);
      await target.writeAsString('existing helper');
      final utilities = await Directory('${directory.path}/utilities').create();
      for (final utility in ['sha256sum', 'shasum', 'chmod', 'mv']) {
        final script = File('${utilities.path}/$utility');
        final body = switch (utility) {
          'sha256sum' when scenario == 'shasum' => 'exit 127',
          'sha256sum' || 'shasum' when scenario == 'hash-failure' =>
            'echo "${harness.digest}  file"; exit 1',
          'sha256sum' ||
          'shasum' when scenario == 'checksum-mismatch' => 'echo "wrong  file"',
          'sha256sum' => r'/usr/bin/shasum -a 256 "$@"',
          'shasum' => r'/usr/bin/shasum "$@"',
          'chmod' when scenario == 'chmod-failure' => 'exit 1',
          'mv' when scenario == 'rename-failure' => 'exit 1',
          _ => '/bin/$utility "\$@"',
        };
        await script.writeAsString('#!/bin/sh\n$body\n');
        final chmod = await Process.run('/bin/chmod', ['700', script.path]);
        expect(chmod.exitCode, 0);
      }
      harness.finalize = (command) async {
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {'PATH': utilities.path},
        );
        return result.stdout as String;
      };
      final install = harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: (_) async => true,
      );
      if (scenario == 'sha256sum' || scenario == 'shasum') {
        await install;
        expect(await target.readAsBytes(), harness.binary);
        expect(target.statSync().mode & 0x1ff, 0x1c0);
        expect(File(remote.uploadedPath!).existsSync(), isFalse);
        verifyNever(() => harness.sftp.remove(any()));
      } else {
        await expectLater(
          install,
          throwsA(
            isA<MonkeyMuxInstallException>().having(
              (error) => error.message,
              'message',
              contains('Remote command failed with exit status'),
            ),
          ),
        );
        expect(await target.readAsString(), 'existing helper');
        verify(() => harness.sftp.remove(remote.uploadedPath!)).called(1);
        expect(harness.commands, hasLength(3));
      }
      expect(
        harness.commands.where((command) => command.contains('.tmp')),
        hasLength(1),
      );
    }, skip: Platform.isWindows);
  }

  test(
    'Windows launcher command runs through cmd and prunes unused builds',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'monkeymux-launcher-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final home = '${directory.path}/home’s folder';
      final harness = _InstallHarness(
        windows: true,
        remote: _FakeRemoteFileService(
          homeDirectory: '/${home.replaceAll(r'\', '/')}',
        )..uploaded = true,
      );
      when(() => harness.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            harness.commands.add(command);
            return _execSession(
              _windowsOutputForCommand(
                command,
                expectedSha: harness.digest,
                remoteFileService: harness.remote,
              ),
            );
          });
      final root = '$home/.monkeyssh/bin/monkeymux';
      final current = File(
        '$root/9.9.9/windows-amd64/${harness.digest}/monkeymux.exe',
      );
      await current.parent.create(recursive: true);
      await current.writeAsBytes(harness.binary);
      for (final version in ['0.1.1', '0.1.2']) {
        final retained = File('$root/$version/windows-amd64/monkeymux.exe');
        await retained.parent.create(recursive: true);
        await retained.writeAsBytes(harness.binary);
      }
      final previous = File('$root/0.1.0/windows-amd64/monkeymux.exe');
      await previous.parent.create(recursive: true);
      await previous.writeAsBytes(harness.binary);
      await previous.setLastModified(
        DateTime.now().subtract(const Duration(days: 30)),
      );
      await harness.installer.ensureInstalled(harness.session);
      await _waitUntil(
        () =>
            harness.commands.where((c) => c.startsWith('powershell ')).length ==
            2,
      );
      final commands = harness.commands.where(
        (c) => c.startsWith('powershell '),
      );
      final command = commands.first;
      final cleanup = commands.last;
      expect(cleanup.length, lessThan(7500));
      expect(command.length, lessThan(7500));
      final batch = File('${directory.path}/install.cmd');
      await batch.writeAsString('@echo off\r\n$command\r\n');
      final result = await Process.run('cmd.exe', [
        '/d',
        '/c',
        batch.path,
      ]).timeout(const Duration(seconds: 20));
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('MONKEYMUX_LAUNCHER_MANAGED'));
      expect(previous.existsSync(), isTrue);
      final cleanupBatch = File('${directory.path}/cleanup.cmd');
      await cleanupBatch.writeAsString('@echo off\r\n$cleanup\r\n');
      final cleaned = await Process.run('cmd.exe', [
        '/d',
        '/c',
        cleanupBatch.path,
      ]).timeout(const Duration(seconds: 20));
      expect(
        cleaned.exitCode,
        0,
        reason: '${cleaned.stdout}\n${cleaned.stderr}',
      );
      expect(cleaned.stdout, contains('MONKEYMUX_CLEANUP:1:0'));
      expect(previous.existsSync(), isFalse);
      expect(current.existsSync(), isTrue);
      final pointer = File('$home/.local/bin/.monkeymux-current');
      expect(
        await pointer.readAsString(),
        contains('9.9.9\\windows-amd64\\${harness.digest}\\monkeymux.exe'),
      );

      // A custom launcher must leave both its pointer and old builds alone.
      final launcher = File('$home/.local/bin/monkeymux.cmd');
      await launcher.writeAsString('@REM custom launcher\r\n');
      await previous.parent.create(recursive: true);
      await previous.writeAsBytes(harness.binary);
      await previous.setLastModified(
        DateTime.now().subtract(const Duration(days: 30)),
      );
      final custom = await Process.run('cmd.exe', [
        '/d',
        '/c',
        batch.path,
      ]).timeout(const Duration(seconds: 20));
      expect(custom.exitCode, 0, reason: '${custom.stdout}\n${custom.stderr}');
      expect(custom.stdout, contains('MONKEYMUX_LAUNCHER_PRESERVED'));
      expect(custom.stdout, isNot(contains('MONKEYMUX_CLEANUP')));
      expect(await launcher.readAsString(), '@REM custom launcher\r\n');
      expect(previous.existsSync(), isTrue);
    },
    skip: !Platform.isWindows,
    tags: ['windows-ci'],
  );

  test(
    'Windows installs beside locked builds and reuses the verified copy',
    () async {
      final harness = _InstallHarness(
        windows: true,
        remote: _FakeRemoteFileService(homeDirectory: '/C:/Users/proof’s'),
      );
      const directory =
          '/C:/Users/proof’s/.monkeyssh/bin/monkeymux/9.9.9/windows-amd64';
      final target = '$directory/${harness.digest}/monkeymux.exe';
      final locked = {
        '$directory/monkeymux.exe',
        '$directory/${'a' * 64}/monkeymux.exe',
      };
      final files = {...locked};
      when(() => harness.sftp.remove(any())).thenAnswer((invocation) async {
        final path = invocation.positionalArguments.single as String;
        if (locked.contains(path)) {
          return Future<void>.error(
            SftpStatusError(
              SftpStatusCode.permissionDenied,
              'running executable',
            ),
          );
        }
        if (!files.remove(path)) {
          return Future<void>.error(
            SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
          );
        }
      });
      when(() => harness.sftp.rename(any(), any()))
          .thenAnswer((invocation) async {
            final destination = invocation.positionalArguments[1] as String;
            expect(destination, target);
            expect(files.contains(destination), isFalse);
            files.add(destination);
          });
      when(() => harness.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            harness.commands.add(command);
            return _execSession(
              _windowsOutputForCommand(
                command,
                expectedSha: harness.digest,
                remoteFileService: harness.remote,
              ),
            );
          });

      final installed = await harness.installer.ensureInstalled(
        harness.session,
        confirmInstall: (_) async => true,
      );
      expect(installed.installedDuringCall, isTrue);
      expect(files, {...locked, target});
      expect(harness.remote.uploadCount, 1);
      harness.installer.clearCache(harness.session.connectionId);
      final reused = await harness.installer.ensureInstalled(harness.session);
      expect(reused.executablePath, installed.executablePath);
      expect(reused.installedDuringCall, isFalse);
      expect(harness.remote.uploadCount, 1);
      // One launcher from the install, one from the reuse in the background.
      List<String> launchers() => harness.commands
          .where((command) => command.startsWith('powershell '))
          .map(decodeEncodedPowerShell)
          .where((script) => script.contains('MONKEYMUX_LAUNCHER_MANAGED'))
          .toList();
      await _waitUntil(() => launchers().length >= 2);
      expect(launchers(), hasLength(2));
      expect(
        launchers().last,
        contains('9.9.9\\windows-amd64\\${harness.digest}\\monkeymux.exe'),
      );
    },
  );

  for (final failWith in ['confirmation', 'declined', 'upload']) {
    test(
      'passive install stops after $failWith and explicit retry recovers',
      () async {
        final harness = _InstallHarness();
        if (failWith == 'upload') {
          harness.finalize = (_) async => '__monkeymux_exec_done__:1\n';
        }
        final first = harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: failWith == 'confirmation'
              ? null
              : (_) async => failWith != 'declined',
        );
        await expectLater(first, throwsA(isA<MonkeyMuxInstallException>()));
        final commandCount = harness.commands.length;
        for (var i = 0; i < 3; i++) {
          await expectLater(
            harness.installer.ensureInstalled(harness.session),
            throwsA(isA<MonkeyMuxInstallException>()),
          );
        }
        expect(harness.commands, hasLength(commandCount));
        harness.finalize = null;
        harness.remote.uploaded = false;
        var prompted = false;
        final recovered = await harness.installer.ensureInstalled(
          harness.session,
          confirmInstall: (_) async {
            prompted = true;
            return true;
          },
        );
        expect(prompted, isTrue);
        expect(recovered.installedDuringCall, isTrue);
        expect(
          await harness.installer.ensureInstalled(harness.session),
          same(recovered),
        );
      },
    );
  }

  test(
    'an install on one connection lets its siblings use the helper',
    () async {
      final harness = _InstallHarness();
      final session = harness.session;
      final sibling = SshSession(
        connectionId: session.connectionId + 100000,
        hostId: session.hostId,
        client: harness.client,
        config: session.config,
      );
      addTearDown(() => harness.installer.clearCache(sibling.connectionId));
      await expectLater(
        harness.installer.ensureInstalled(sibling),
        throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
      );
      await harness.installer.ensureInstalled(
        session,
        confirmInstall: (_) async => true,
      );
      final found = await harness.installer.ensureInstalled(sibling);
      expect(found.installedDuringCall, isFalse);
    },
  );

  test(
    'a check that began before a sibling install does not block the helper',
    () async {
      final harness = _InstallHarness();
      final session = harness.session;
      final siblingClient = MockSshClient();
      final checked = Completer<void>();
      final release = Completer<void>();
      when(siblingClient.sftp).thenAnswer((_) async => harness.sftp);
      when(() => siblingClient.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            // Read the host now, but deliver a helper check only on release.
            final output = _outputForCommand(
              command,
              expectedSha: harness.digest,
              remoteFileService: harness.remote,
            );
            if (!command.contains('uname -s') && !checked.isCompleted) {
              checked.complete();
              await release.future;
            }
            return _execSession(output);
          });
      final sibling = SshSession(
        connectionId: session.connectionId + 100000,
        hostId: session.hostId,
        client: siblingClient,
        config: session.config,
      );
      addTearDown(() => harness.installer.clearCache(sibling.connectionId));
      final stale = expectLater(
        harness.installer.ensureInstalled(sibling),
        throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
      );
      await checked.future;
      await harness.installer.ensureInstalled(
        session,
        confirmInstall: (_) async => true,
      );
      release.complete();
      await stale;
      final found = await harness.installer.ensureInstalled(sibling);
      expect(found.installedDuringCall, isFalse);
    },
  );

  test('disconnect clears passive install failure', () async {
    final harness = _InstallHarness();
    await expectLater(
      harness.installer.ensureInstalled(harness.session),
      throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
    );
    final commandCount = harness.commands.length;
    harness.installer.clearCache(harness.session.connectionId);
    await expectLater(
      harness.installer.ensureInstalled(harness.session),
      throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
    );
    expect(harness.commands.length, greaterThan(commandCount));
  });

  test(
    'passive probe retries transient channel failure for an existing helper',
    () async {
      final harness = _InstallHarness(
        remote: _FakeRemoteFileService()..uploaded = true,
      );
      var attempts = 0;
      when(harness.client.sftp).thenAnswer((_) async {
        if (++attempts == 1) {
          throw TimeoutException('temporary channel failure');
        }
        return harness.sftp;
      });
      await expectLater(
        harness.installer.ensureInstalled(harness.session),
        throwsA(isA<TimeoutException>()),
      );
      final recovered = await harness.installer.ensureInstalled(
        harness.session,
      );
      expect(recovered.installedDuringCall, isFalse);
      expect(attempts, 2);
      expect(harness.remote.uploadCount, 0);
    },
  );

  for (final failure in [
    null,
    'checksum',
    'blocked',
    'quarantined',
    'remove',
    'rename',
    'final-checksum',
    'final-blocked',
  ]) {
    test(
      'Windows installation preserves replacement semantics: $failure',
      () async {
        final harness = _InstallHarness(
          windows: true,
          remote: _FakeRemoteFileService(homeDirectory: '/C:/Users/proof’s'),
        );
        final remoteFileService = harness.remote;
        final assetBytes = harness.binary;
        final expectedSha = harness.digest;
        final installer = harness.installer;
        final client = harness.client;
        final sftp = harness.sftp;
        final session = harness.session;
        final renames = <(String, String)>[];
        final commands = <String>[];
        when(() => sftp.remove(any())).thenAnswer((invocation) async {
          final path = invocation.positionalArguments.single as String;
          if (failure == 'remove' && path.endsWith('monkeymux.exe')) {
            return Future<void>.error(
              SftpStatusError(SftpStatusCode.permissionDenied, 'locked'),
            );
          }
        });
        when(() => sftp.rename(any(), any())).thenAnswer((invocation) async {
          if (failure == 'rename') {
            return Future<void>.error(
              SftpStatusError(SftpStatusCode.failure, 'rename failed'),
            );
          }
          renames.add((
            invocation.positionalArguments[0] as String,
            invocation.positionalArguments[1] as String,
          ));
        });
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          final command = invocation.positionalArguments.single as String;
          commands.add(command);
          if (command.contains('certutil') && remoteFileService.uploaded) {
            final output = switch (failure) {
              'checksum' => 'bad checksum',
              'final-checksum' when renames.isNotEmpty => 'bad checksum',
              'blocked' => _certutilVirusInfected,
              'final-blocked' when renames.isNotEmpty => _certutilVirusInfected,
              'quarantined' =>
                'CertUtil: -hashfile command FAILED: 0x80070002 '
                    '(WIN32: 2 ERROR_FILE_NOT_FOUND)\r\n',
              _ => null,
            };
            if (output != null) {
              return _execSession(output, encoding: latin1);
            }
          }
          return _execSession(
            _windowsOutputForCommand(
              command,
              expectedSha: expectedSha,
              remoteFileService: remoteFileService,
            ),
          );
        });
        final install = installer.ensureInstalled(
          session,
          confirmInstall: (_) async => true,
        );

        if (failure != null) {
          await expectLater(
            install,
            throwsA(switch (failure) {
              'remove' || 'rename' => isA<SftpStatusError>(),
              'blocked' ||
              'quarantined' ||
              'final-blocked' => isA<MonkeyMuxHelperBlockedException>(),
              _ => allOf(
                isA<MonkeyMuxInstallException>(),
                isNot(isA<MonkeyMuxHelperBlockedException>()),
              ),
            }),
          );
          expect(remoteFileService.uploadedBytes, assetBytes);
          final published = failure.startsWith('final-');
          expect(renames, hasLength(published ? 1 : 0));
          if (!published) {
            verify(() => sftp.remove(remoteFileService.uploadedPath!))
                .called(1);
          }
          if (failure == 'checksum') {
            verifyNever(
              () => sftp.remove(any(that: endsWith('monkeymux.exe'))),
            );
          }
          expect(
            commands.any((command) => command.contains('powershell')),
            isFalse,
          );
          return;
        }
        final installation = await install;
        expect(installation.platform, 'windows-amd64');
        expect(installation.isWindows, isTrue);
        expect(
          installation.executablePath,
          r'C:\Users\proof’s\.monkeyssh\bin\monkeymux\9.9.9\windows-amd64\'
          '$expectedSha\\monkeymux.exe',
        );
        expect(installation.installedDuringCall, isTrue);
        expect(remoteFileService.uploadCount, 1);
        expect(renames, hasLength(1));
        expect(
          renames.single.$2,
          '/C:/Users/proof’s/.monkeyssh/bin/monkeymux/9.9.9/windows-amd64/'
          '$expectedSha/monkeymux.exe',
        );
        final launcherCommand = commands.firstWhere(
          (command) =>
              command.contains('powershell -NoProfile -NonInteractive'),
        );
        final launcherScript = decodeEncodedPowerShell(launcherCommand);
        expect(launcherCommand.length, lessThan(7500));
        for (final matcher in [
          contains(r'.local\bin\monkeymux.cmd'),
          contains(r"'C:\Users\proof’’s\.local\bin\monkeymux.cmd'"),
          contains(r"'C:\Users\proof’’s\.local\bin\.monkeymux-current'"),
          contains('%~dp0.monkeymux-current'),
          contains(r'%~dp0..\..\.monkeyssh\bin\monkeymux'),
          isNot(contains('%USERPROFILE%')),
          contains('9.9.9\\windows-amd64\\$expectedSha\\monkeymux.exe'),
          contains('[System.IO.File]::Replace'),
          contains(r'$exists = Test-Path -LiteralPath $path'),
          contains(r'if ($exists -and $first -ne $managedMarker)'),
          isNot(contains(r'if ($null -eq $first)')),
        ]) {
          expect(launcherScript, matcher);
        }
        expect(
          launcherScript.indexOf(r'-Destination $pointer'),
          lessThan(launcherScript.indexOf(r'-Destination $path')),
        );
        expect(launcherScript, isNot(contains('Copy-Item')));
      },
    );
  }

  group('one command probes the host and checks the helper', () {
    for (final shell in [
      '/bin/sh',
      '/bin/bash',
      '/bin/zsh',
      '/bin/dash',
      '/usr/bin/dash',
      '/bin/ksh',
    ]) {
      for (final (system, signed) in [
        (_linuxSystem, false),
        ((os: 'Linux', arch: 'x86_64', platform: 'linux-amd64'), false),
        (_macSystem, false),
        (_macSystem, true),
        ((os: 'Darwin', arch: 'arm64', platform: 'darwin-arm64'), true),
      ]) {
        test('$shell on ${system.platform}, signed=$signed', () async {
          final host = await _ShellHost.create(
            system: system,
            shell: shell,
            signed: signed,
          );
          final digest = host.harness.digest;
          host.environment['SELECTION'] = '9.9.9 $digest';
          await host.installHelper();
          final installation = await host.connect();
          expect(installation.installedDuringCall, isFalse);
          expect(installation.platform, system.platform);
          expect(
            installation.executablePath,
            signed
                ? '${host.home}/.monkeyssh/bin/monkeymux/'
                      'signed-9.9.9-$digest/${system.platform}/monkeymux'
                : host.helper,
          );
          expect(host.checks, hasLength(1));
          expect(host.ran.take(2), signed ? ['codesign', 'mac-select'] : []);
          verifyNever(host.harness.client.sftp);
        }, skip: !File(shell).existsSync());
      }
    }

    for (final signed in [false, true]) {
      final system = signed ? _macSystem : _linuxSystem;
      test('asks to install a missing helper, signed=$signed', () async {
        final host = await _ShellHost.create(system: system, signed: signed);
        await expectLater(
          host.connect(),
          throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
        );
        expect(host.harness.commands, hasLength(1));
        expect(host.ran, isEmpty);
      });

      test('symlinked helper keeps its meaning, signed=$signed', () async {
        final host = await _ShellHost.create(system: system, signed: signed);
        final elsewhere = '${host.directory.path}/elsewhere';
        await host.installHelper(path: elsewhere);
        await Link(host.helper).create(elsewhere, recursive: true);
        if (signed) {
          await expectLater(
            host.connect(),
            throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
          );
          expect(host.ran, isEmpty);
        } else {
          expect((await host.connect()).executablePath, host.helper);
        }
        expect(host.checks, hasLength(1));
      });
    }

    test('asks to install over a helper with the wrong hash', () async {
      final host = await _ShellHost.create(system: _linuxSystem);
      await host.installHelper(bytes: utf8.encode('other build'));
      await expectLater(
        host.connect(),
        throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
      );
      expect(host.harness.commands, hasLength(1));
    });

    test('never runs a Mac helper that fails codesign', () async {
      final host = await _ShellHost.create(system: _macSystem, signed: true);
      host.environment.addAll({
        'UNTRUSTED': '1',
        'SELECTION': '9.9.9 ${host.harness.digest}',
      });
      await host.installHelper();
      await expectLater(
        host.connect(),
        throwsA(isA<MonkeyMuxInstallConfirmationRequiredException>()),
      );
      expect(host.ran, ['codesign']);
    });

    test('reports a failed mac-select instead of asking to install', () async {
      final host = await _ShellHost.create(system: _macSystem, signed: true);
      host.environment['SELECT_FAILS'] = '1';
      await host.installHelper();
      await expectLater(
        host.connect(),
        throwsA(
          isA<MonkeyMuxInstallException>().having(
            (error) => error.message,
            'message',
            'Remote command failed with exit status 1.',
          ),
        ),
      );
      expect(host.ran, ['codesign', 'mac-select']);
    });

    test('skips the launcher when it already names current', () async {
      final host = await _ShellHost.create(system: _macSystem, signed: true);
      host.environment['SELECTION'] = '9.9.9 ${host.harness.digest}';
      await host.installHelper();
      await Link('${host.home}/.local/bin/monkeymux')
          .create(host.helper, recursive: true);
      await host.connect();
      await _waitUntil(
        () => host.harness.commands.last.endsWith(' prune-builds'),
      );
      expect(host.harness.commands, hasLength(2));
    });

    for (final (name, home) in [
      ('empty', ''),
      ('relative', 'relative'),
      ('multi-line', '/tmp/a\nb'),
      ('marker-like', '/tmp/a\n__monkeymux_helper_check__:linux-arm64:1'),
      ('carriage return', null),
      ('trailing slash', null),
    ]) {
      test('$name HOME falls back to a separate check', () async {
        final host = await _ShellHost.create(
          system: _linuxSystem,
          homeName: name == 'carriage return' ? 'home\r' : 'home',
        );
        host.environment['HOME'] =
            home ?? (name == 'trailing slash' ? '${host.home}/' : host.home);
        await host.installHelper();
        final target = host.home;
        final separate = <String>[];
        host.answer = (command) {
          if (command.contains('uname -s') || separate.isNotEmpty) return null;
          separate.add(command);
          return null;
        };
        expect((await host.connect()).executablePath, host.helper);
        expect(host.checks, hasLength(2));
        expect(
          separate.single,
          contains("'$target/.monkeyssh/bin/monkeymux/9.9.9/linux-arm64/"),
        );
        if (name == 'trailing slash') {
          verifyNever(host.harness.client.sftp);
        } else {
          verify(host.harness.client.sftp).called(1);
        }
      });
    }

    test('a HOME that ends in a space is used as it is', () async {
      final host = await _ShellHost.create(
        system: _linuxSystem,
        homeName: 'home ',
      );
      await host.installHelper();
      expect((await host.connect()).executablePath, host.helper);
      expect(host.checks, hasLength(1));
    });

    test('unsupported platform gives the same error', () async {
      final host = await _ShellHost.create(
        system: (os: 'Linux', arch: 'riscv64', platform: 'linux-arm64'),
      );
      await expectLater(
        host.connect(),
        throwsA(
          isA<MonkeyMuxInstallException>().having(
            (error) => error.message,
            'message',
            'MonkeyMux is not bundled for linux-riscv64.',
          ),
        ),
      );
      expect(host.harness.commands, hasLength(1));
    });

    for (final reported in [false, true]) {
      test('a shell that ends during the check gets a separate check '
          '(result printed=$reported)', () async {
        final host = await _ShellHost.create(system: _linuxSystem);
        await host.installHelper();
        final result = reported
            ? '__monkeymux_helper_check__:linux-arm64:0\n'
                  '${host.harness.digest}\n'
            : '';
        host.answer = (command) => command.contains('uname -s')
            ? Future.value('Linux\naarch64\n${host.home}\n$result')
            : null;
        expect((await host.connect()).executablePath, host.helper);
        expect(host.checks, hasLength(2));
        verify(host.harness.client.sftp).called(1);
      });
    }

    for (final output in [
      '',
      // What cmd.exe can print for the parts it runs after `||` and `;`.
      'launcher-current; }; else echo missing; fi\r\nmissing; fi\r\n',
    ]) {
      test('unidentified Windows reaches the Windows probe '
          '(output=${output.isNotEmpty})', () async {
        final harness = _InstallHarness(platform: 'windows-amd64');
        harness.remote.uploaded = true;
        when(() => harness.client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              final command = invocation.positionalArguments.single as String;
              harness.commands.add(command);
              return _execSession(
                command.contains('uname -s')
                    ? output
                    : _windowsOutputForCommand(
                        command,
                        expectedSha: harness.digest,
                        remoteFileService: harness.remote,
                      ),
              );
            });
        final installation = await harness.installer.ensureInstalled(
          harness.session,
        );
        expect(installation.platform, 'windows-amd64');
        expect(harness.commands[1], startsWith('cmd /c echo %OS%'));
      });
    }
  }, skip: Platform.isWindows);

  // On a Mac with a release-cache hit, execute the same shell commands
  // as an SSH login in a disposable home. The app's actual codesign test
  // must succeed before the installer can run a cached executable.
  test(
    'Developer ID helper installs, reuses and repairs its launcher',
    () async {
      final cache = Platform.environment['MONKEYMUX_SIGNED_TEST_CACHE'];
      if (cache == null || cache.isEmpty) {
        markTestSkipped('No release cache configured');
        return;
      }
      final manifest = await MonkeyMuxManifest.load();
      final machine = (await Process.run('/usr/bin/uname', [
        '-m',
      ])).stdout.toString().trim();
      final arch = machine == 'arm64' ? 'arm64' : 'amd64';
      final platform = 'darwin-$arch';
      final unsigned = manifest.entryForPlatform(platform)!;
      final signed = File('$cache/${unsigned.sha256}/monkeymux');
      if (!signed.existsSync()) {
        markTestSkipped('No signed helper matching this exact build');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('mux signed ');
      final home = await dir.resolveSymbolicLinks();
      final remote = _FakeRemoteFileService(
        homeDirectory: home,
        writeUploads: true,
      );
      final h = _InstallHarness(
        version: manifest.version,
        darwinArch: arch,
        signed: true,
        binaryBytes: await signed.readAsBytes(),
        remote: remote,
      );
      final pending = <Future<ProcessResult>>[];
      addTearDown(() async {
        await Future.wait(pending);
        await dir.delete(recursive: true);
      });
      when(() => h.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            h.commands.add(command);
            final process = Process.run(
              '/bin/zsh',
              ['-f', '-c', command],
              workingDirectory: home,
              environment: {'HOME': home, 'PATH': '/usr/bin:/bin'},
              includeParentEnvironment: false,
            );
            pending.add(process);
            return _execSession((await process).stdout as String);
          });
      Future<MonkeyMuxInstallation> connect() {
        h.installer.clearCache(h.session.connectionId);
        return h.installer.ensureInstalled(
          h.session,
          confirmInstall: (_) async => true,
        );
      }

      final first = await connect();
      expect(first.installedDuringCall, isTrue);
      final current =
          '$home/.monkeyssh/bin/monkeymux/current/$platform/monkeymux';
      final launcher = Link('$home/.local/bin/monkeymux');
      expect(await launcher.target(), current);
      h.commands.clear();
      final second = await connect();
      expect(second.executablePath, first.executablePath);
      expect(second.installedDuringCall, isFalse);
      expect(
        h.commands.where((c) => !c.endsWith(' prune-builds')),
        hasLength(1),
      );
      await launcher.delete();
      expect((await connect()).installedDuringCall, isFalse);
      expect(await launcher.target(), current);
      expect(remote.uploadCount, 1);
    },
    skip: !Platform.isMacOS,
  );

  test(
    'an interrupted check cannot truncate a multiline home at a marker',
    () async {
      final harness = _InstallHarness(platform: 'linux-arm64');
      harness.remote.uploaded = true;
      when(() => harness.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((invocation) async {
            final command = invocation.positionalArguments.single as String;
            harness.commands.add(command);
            if (command.contains('uname -s')) {
              return _execSession(
                'welcome\n__monkeymux_exec_start__\nLinux\naarch64\n/tmp/other\n__monkeymux_helper_check__:linux-arm64:0\n',
              );
            }
            return _execSession(
              _outputForCommand(
                command,
                expectedSha: harness.digest,
                remoteFileService: harness.remote,
              ),
            );
          });
      final installation = await harness.installer.ensureInstalled(
        harness.session,
      );
      expect(installation.executablePath, startsWith('/home/proof/'));
      expect(harness.commands[1], isNot(contains('/tmp/other')));
      verify(harness.client.sftp).called(1);
    },
  );

  test('a platform-only query does not select or run a helper', () async {
    final harness = _InstallHarness(signed: true);
    expect(
      await harness.installer.probePlatform(harness.session),
      'darwin-arm64',
    );
    expect(harness.commands.single, isNot(contains('mac-select')));
    expect(harness.commands.single, isNot(contains('readlink')));
  });

  for (final banner in [false, true]) {
    testWidgets(
      'a stuck Mac launcher cannot block verified reuse (banner=$banner)',
      (tester) async {
        final harness = _InstallHarness(signed: true);
        final streams = <StreamController<Uint8List>>[];
        when(
          () => harness.client.execute(any(), pty: any(named: 'pty')),
        ).thenAnswer((invocation) async {
          final command = invocation.positionalArguments.single as String;
          harness.commands.add(command);
          if (command.contains('/usr/bin/readlink')) {
            final hanging = MockSessionWithChannel();
            final stdout = StreamController<Uint8List>();
            streams.add(stdout);
            when(() => hanging.stdout).thenAnswer((_) => stdout.stream);
            when(() => hanging.stderr).thenAnswer((_) => const Stream.empty());
            if (command.contains('uname -s')) {
              stdout.add(
                utf8.encode(
                  '${banner ? 'Welcome!\n\n__monkeymux_exec_start__\n' : ''}Darwin\narm64\n/home/proof\n',
                ),
              );
            }
            return hanging;
          }
          if (command.contains(' mac-select ')) {
            return _execSession(_markedOutput('9.9.9 ${harness.digest}'));
          }
          return _execSession(_markedOutput(''));
        });
        Object? failure;
        MonkeyMuxInstallation? result;
        unawaited(
          harness.installer
              .ensureInstalled(harness.session)
              .then<void>(
                (v) {
                  result = v;
                },
                onError: (Object e) {
                  failure = e;
                },
              ),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 21));
        await tester.pump();
        await tester.pump(const Duration(seconds: 21));
        for (final s in streams) {
          s.close().ignore();
        }
        expect(harness.commands.last, contains('/usr/bin/codesign'));
        expect(harness.commands.last, isNot(contains('readlink')));
        expect(failure, isNull);
        expect(result?.installedDuringCall, isFalse);
        expect(
          result?.executablePath,
          contains('/home/proof/.monkeyssh/bin/monkeymux/signed-9.9.9-'),
        );
        expect(
          harness.commands.where((c) => c.contains(' mac-select ')),
          hasLength(2),
        );
        expect(
          harness.commands.where((c) => c.contains(' mac-launcher')),
          isEmpty,
        );
        verify(harness.client.sftp).called(1);
      },
    );
  }

  testWidgets('a hanging helper check is repeated separately', (tester) async {
    final harness = _InstallHarness(platform: 'linux-arm64');
    harness.remote.uploaded = true;
    final hanging = MockSessionWithChannel();
    final stdout = StreamController<Uint8List>();
    when(() => hanging.stdout).thenAnswer((_) => stdout.stream);
    when(() => hanging.stderr).thenAnswer((_) => const Stream.empty());
    when(() => harness.client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((invocation) async {
          final command = invocation.positionalArguments.single as String;
          harness.commands.add(command);
          if (command.contains('uname -s')) return hanging;
          return _execSession(
            _outputForCommand(
              command,
              expectedSha: harness.digest,
              remoteFileService: harness.remote,
            ),
          );
        });
    MonkeyMuxInstallation? installation;
    unawaited(
      harness.installer
          .ensureInstalled(harness.session)
          .then((value) => installation = value),
    );
    await tester.pump();
    stdout.add(utf8.encode('Linux\naarch64\n/home/proof\n'));
    await tester.pump(const Duration(seconds: 21));
    await tester.pump();
    await tester.pump(const Duration(seconds: 21));
    expect(installation?.platform, 'linux-arm64');
    expect(
      installation?.executablePath,
      '/home/proof/.monkeyssh/bin/monkeymux/9.9.9/linux-arm64/monkeymux',
    );
    stdout.close().ignore();
  });
}

/// A host with a real home directory and shell. `uname`, `sha256sum` and
/// `codesign` are replaced; everything else in the command runs as sent.
class _ShellHost {
  _ShellHost._(this.directory, this.home, this.system, this.shell, this.signed);

  static Future<_ShellHost> create({
    required ({String os, String arch, String platform}) system,
    String shell = '/bin/sh',
    bool signed = false,
    String homeName = r'''it's "my" $HOME `x` home''',
  }) async {
    final directory = await Directory.systemTemp.createTemp('monkeymux-probe-');
    final home = '${directory.path}/$homeName';
    await Directory(home).create(recursive: true);
    final host = _ShellHost._(directory, home, system, shell, signed);
    addTearDown(host._close);
    await host._script(
      '${directory.path}/bin/uname',
      '[ "\$1" = -s ] && echo ${system.os} || echo ${system.arch}',
    );
    await host._script(
      '${directory.path}/bin/sha256sum',
      r'exec /usr/bin/shasum -a 256 "$@"',
    );
    await host._script(
      '${directory.path}/bin/codesign',
      r'echo codesign >> "$RAN"; [ -z "$UNTRUSTED" ]',
    );
    host.harness = _InstallHarness(
      platform: system.platform,
      signed: signed,
      remote: _FakeRemoteFileService(homeDirectory: home),
      binaryText: signed
          ? '#!/bin/sh\necho "\$1" >> "\$RAN"\n'
                '[ -z "\$SELECT_FAILS" ] || exit 1\necho "\$SELECTION"\n'
          : 'monkeymux-binary',
    );
    when(() => host.harness.client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((invocation) async {
          final command = invocation.positionalArguments.single as String;
          host.harness.commands.add(command);
          return _execSession(
            await (host.answer?.call(command) ?? host.run(command)),
          );
        });
    return host;
  }

  final Directory directory;
  final String home;
  final ({String os, String arch, String platform}) system;
  final String shell;
  final bool signed;
  final environment = <String, String>{};
  Future<String>? Function(String command)? answer;
  late final _InstallHarness harness;
  final _running = <Future<ProcessResult>>[];
  bool _closed = false;

  String get helper =>
      '$home/.monkeyssh/bin/monkeymux/${signed ? 'current' : '9.9.9'}/'
      '${system.platform}/monkeymux';
  File get _ran => File('${directory.path}/ran');

  /// The substituted programs that ran, in order.
  List<String> get ran => _ran.existsSync() ? _ran.readAsLinesSync() : [];

  Future<void> _script(String path, String body) async {
    final file = await File(path).create(recursive: true);
    await file.writeAsString('#!/bin/sh\n$body\n');
    await Process.run('/bin/chmod', ['700', path]);
  }

  Future<void> installHelper({List<int>? bytes, String? path}) async {
    final file = await File(path ?? helper).create(recursive: true);
    await file.writeAsBytes(bytes ?? harness.binary);
    await Process.run('/bin/chmod', ['700', file.path]);
  }

  /// Waits for the launcher refresh and cleanup, which outlive a connect and
  /// write to [directory], before deleting it.
  Future<void> _close() async {
    _closed = true;
    await Future.wait(_running);
    await directory.delete(recursive: true);
  }

  Future<String> run(String command) async {
    if (_closed) return '';
    final process = _runInShell(command);
    _running.add(process);
    final result = await process;
    return result.stdout as String;
  }

  Future<ProcessResult> _runInShell(String command) => Process.run(
    shell,
    [
      '-c',
      command.replaceAll('/usr/bin/codesign', '${directory.path}/bin/codesign'),
    ],
    workingDirectory: directory.path,
    environment: {
      'HOME': home,
      'PATH': '${directory.path}/bin:/usr/bin:/bin',
      'RAN': _ran.path,
      'SELECTION': 'missing',
      ...environment,
    },
    includeParentEnvironment: false,
  );

  Future<MonkeyMuxInstallation> connect() =>
      harness.installer.ensureInstalled(harness.session);

  /// Commands other than the launcher refresh and cleanup, which run later.
  List<String> get checks => harness.commands
      .where(
        (c) =>
            !c.contains('mkdir -p') &&
            !c.contains(' mac-launcher') &&
            !c.contains(' prune-builds'),
      )
      .toList();
}

const _linuxSystem = (os: 'Linux', arch: 'aarch64', platform: 'linux-arm64');
const _macSystem = (os: 'Darwin', arch: 'x86_64', platform: 'darwin-amd64');

class _InstallHarness {
  _InstallHarness({
    String? encoding,
    _FakeRemoteFileService? remote,
    bool windows = false,
    String version = '9.9.9',
    String darwinArch = 'arm64',
    String? platform,
    bool signed = false,
    String binaryText = 'monkeymux-binary',
    Uint8List? binaryBytes,
    Map<String, Uint8List>? assets,
    int hostId = 1,
  }) : remote = remote ?? _FakeRemoteFileService(),
       binary = binaryBytes ?? Uint8List.fromList(utf8.encode(binaryText)) {
    bundle = _FakeAssetBundle(
      assets ??
          {
            'assets/test/monkeymux': switch (encoding) {
              'xz' => XZEncoder().encodeBytes(binary),
              'xz-mismatch' => XZEncoder().encodeBytes(
                Uint8List(binary.length),
              ),
              'invalid-xz' => Uint8List.fromList(
                utf8.encode('not an xz archive'),
              ),
              _ => binary,
            },
          },
    );
    installer = MonkeyMuxInstallerService(
      manifestFuture: Future.value(
        MonkeyMuxManifest.fromJson({
          'version': version,
          'entries': [
            {
              'platform':
                  platform ??
                  (windows ? 'windows-amd64' : 'darwin-$darwinArch'),
              'asset': 'assets/test/monkeymux',
              'encoding': (encoding?.contains('xz') ?? false) ? 'xz' : encoding,
              'sha256': digest,
              if (encoding?.contains('xz') ?? false)
                'archiveSha256': sha256
                    .convert(bundle.assets['assets/test/monkeymux']!)
                    .toString(),
              'size': binary.length,
              if (signed)
                'macosSigningIdentifier': 'xyz.depollsoft.monkeyssh.monkeymux',
            },
          ],
        }),
      ),
      remoteFileService: this.remote,
      assetBundle: bundle,
    );
    if (windows) {
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
    }
    addTearDown(dispose);
    when(sftp.close).thenAnswer((_) async {});
    when(() => client.isClosed).thenReturn(false);
    when(() => sftp.remove(any())).thenAnswer((_) async {});
    when(client.sftp).thenAnswer((_) async => sftp);
    when(
      () => client.execute(
        any(),
        pty: any(named: 'pty'),
        cancelled: any(named: 'cancelled'),
      ),
    ).thenAnswer((invocation) async {
      final command = invocation.positionalArguments.single as String;
      commands.add(command);
      return _execSession(
        command.contains('mv -f') && finalize != null
            ? await finalize!(command)
            : _outputForCommand(
                command,
                expectedSha: digest,
                remoteFileService: this.remote,
              ),
      );
    });
    session = SshSession(
      connectionId: _nextConnectionId++,
      hostId: hostId,
      client: client,
      config: const SshConnectionConfig(
        hostname: 'example.com',
        port: 22,
        username: 'proof',
      ),
    );
  }

  static int _nextConnectionId = 800000;
  final Uint8List binary;
  String get digest => sha256.convert(binary).toString();
  final _FakeRemoteFileService remote;
  final client = MockSshClient();
  final sftp = MockSftpClient();
  final commands = <String>[];
  Future<String> Function(String)? finalize;
  late final _FakeAssetBundle bundle;
  late final MonkeyMuxInstallerService installer;
  late final SshSession session;

  void dispose() => installer.clearCache(session.connectionId);
}

/// Routes remote commands issued on a Windows host to canned raw output (the
/// Windows deploy path never uses the POSIX completion-marker wrapper).
String _windowsOutputForCommand(
  String command, {
  required String expectedSha,
  required _FakeRemoteFileService remoteFileService,
}) {
  if (command.contains('echo %OS%')) {
    return 'Windows_NT AMD64 \r\n';
  }
  if (command.contains('certutil')) {
    final digest = remoteFileService.uploaded ? expectedSha : '';
    return 'SHA256 hash of file:\r\n$digest\r\n'
        'CertUtil: -hashfile command completed successfully.\r\n';
  }
  if (command.contains('powershell -NoProfile -NonInteractive')) {
    return 'MONKEYMUX_LAUNCHER_MANAGED\r\n';
  }
  return '';
}

// German output in a legacy code page, which is not valid UTF-8.
const _certutilVirusInfected =
    'CertUtil: -hashfile-Befehl ist fehlgeschlagen: 0x800700e1 '
    '(WIN32/HTTP: 225 ERROR_VIRUS_INFECTED)\r\n'
    'CertUtil: Der Vorgang konnte nicht ausgeführt werden.\r\n';

String _outputForCommand(
  String command, {
  required String expectedSha,
  required _FakeRemoteFileService remoteFileService,
}) {
  if (command.contains('uname -s')) {
    return _markedOutput('Darwin\narm64\n');
  }
  if (command.contains('sha256sum') || command.contains('shasum -a 256')) {
    return _markedOutput(remoteFileService.uploaded ? expectedSha : 'missing');
  }
  return _markedOutput('');
}

String _markedOutput(String output) => '$output\n__monkeymux_exec_done__:0\n';

SSHSession _execSession(String stdoutText, {Encoding encoding = utf8}) {
  final session = MockSessionWithChannel();
  when(() => session.stdout).thenAnswer(
    (_) => Stream<Uint8List>.value(
      Uint8List.fromList(encoding.encode(stdoutText)),
    ),
  );
  when(() => session.stderr).thenAnswer((_) => const Stream<Uint8List>.empty());
  when(session.close).thenReturn(null);
  return session;
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition was not met before timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
