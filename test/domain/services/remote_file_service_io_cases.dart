import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

import '../../helpers/mocks.dart';

class _MockSftpFile extends Mock implements SftpFile {}

class _MockLocalFile extends Mock implements File {}

class _MockRandomAccessFile extends Mock implements RandomAccessFile {}

/// In-memory SFTP server for [RemoteFileService.replaceFileBytes]. Without
/// [posixRename], rename refuses an existing destination like SFTP v3. Names
/// over 255 bytes fail, and with [ignoresMkdirMode] new directories get a
/// default mode that others can enter.
class _ReplaceSftp extends Fake implements SftpClient {
  _ReplaceSftp(this.files);

  final Map<String, List<int>> files;
  final links = <String, String>{};
  final setStats = <String>[];
  final modes = <String, int>{};
  final directories = <String, int>{};

  /// Each opened path with its directory's mode at that moment, or null when
  /// the directory is not one this save created.
  final opened = <String, int?>{};

  /// Paths opened with truncation, which only the in-place fallback does.
  final truncated = <String>[];
  bool posixRename = true;
  bool ignoresMkdirMode = false;
  int originalMode = 0x81ED;
  Object? writeFailure;
  bool failClose = false;
  Object? setStatFailure;
  Object? mkdirFailure;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (!followLink && links.containsKey(path)) {
      return SftpFileAttrs(mode: const SftpFileMode.value(0xA1FF));
    }
    if (!files.containsKey(links[path] ?? path)) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
    }
    return SftpFileAttrs(
      mode: SftpFileMode.value(originalMode),
      userID: 7,
      groupID: 8,
    );
  }

  @override
  Future<String> absolute(String path) async => links[path] ?? path;

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    _checkNameLength(path);
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (mkdirFailure case final failure?) throw failure;
    final mode = attrs?.mode?.value;
    directories[path] = 0x4000 | (ignoresMkdirMode ? 0x1ED : mode ?? 0x1ED);
  }

  @override
  Future<void> rmdir(String dirname) async {
    if (files.keys.any((path) => path.startsWith('$dirname/'))) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'not empty');
    }
    directories.remove(dirname);
  }

  @override
  Future<SftpFile> open(String path, {SftpFileOpenMode? mode}) async {
    _checkNameLength(path);
    if (mode!.flag & SftpFileOpenMode.truncate.flag != 0) truncated.add(path);
    opened[path] = directories[path.substring(0, path.lastIndexOf('/'))];
    files[path] = [];
    return _ReplaceSftpFile(this, path);
  }

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) async {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (setStatFailure case final failure?) throw failure;
    setStats.add(path);
    if (attrs.mode case final mode?) {
      if (directories.containsKey(path)) {
        directories[path] = 0x4000 | mode.value;
      } else {
        modes[path] = mode.value;
      }
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    _checkNameLength(newPath);
    if (!posixRename && files.containsKey(newPath)) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'exists');
    }
    files[newPath] = files.remove(oldPath)!;
    if (modes.remove(oldPath) case final mode?) modes[newPath] = mode;
  }

  void _checkNameLength(String path) {
    if (path.substring(path.lastIndexOf('/') + 1).length > 255) {
      // OpenSSH reports ENAMETOOLONG as a bad message.
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.badMessage, 'name too long');
    }
  }

  @override
  Future<void> remove(String filename) async => files.remove(filename);
}

class _ReplaceSftpFile extends Fake implements SftpFile {
  _ReplaceSftpFile(this.sftp, this.path);

  final _ReplaceSftp sftp;
  final String path;

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int chunkSize = 0,
    int maxPendingRequests = 0,
    int offset = 0,
  }) async {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (sftp.writeFailure case final failure?) throw failure;
    sftp.files[path]!.addAll(data);
  }

  @override
  Future<void> close() async {
    if (sftp.failClose) throw const FileSystemException('close failed');
  }
}

void registerRemoteFileServiceIoTests() {
  group('remote_file_service_io', () {
    late Directory directory;
    late MockSftpClient sftp;
    late _MockSftpFile remoteFile;
    const service = RemoteFileService();

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('remote-file-test-');
      sftp = MockSftpClient();
      remoteFile = _MockSftpFile();
      when(() => sftp.open('/remote/file')).thenAnswer((_) async => remoteFile);
      when(() => remoteFile.close()).thenAnswer((_) async {});
    });

    tearDown(() async {
      await directory.delete(recursive: true);
    });

    test(
      'closes the remote handle when the local download cannot open',
      () async {
        when(() => remoteFile.read())
            .thenAnswer((_) => Stream.value(Uint8List.fromList([1, 2, 3])));

        await expectLater(
          service.downloadFile(
            sftp: sftp,
            remotePath: '/remote/file',
            localPath: '${directory.path}/missing/file',
          ),
          throwsA(isA<FileSystemException>()),
        );

        verify(() => remoteFile.close()).called(1);
      },
    );

    test('closes the remote handle when the download stream fails', () async {
      final failure = SftpStatusError(SftpStatusCode.failure, 'read failed');
      when(() => remoteFile.read())
          .thenAnswer((_) => Stream<Uint8List>.error(failure));

      await expectLater(
        service.downloadFile(
          sftp: sftp,
          remotePath: '/remote/file',
          localPath: '${directory.path}/file',
        ),
        throwsA(same(failure)),
      );

      verify(() => remoteFile.close()).called(1);
    });

    test('downloads all chunks and closes the remote handle', () async {
      when(() => remoteFile.read()).thenAnswer(
        (_) => Stream.fromIterable([
          Uint8List.fromList([0, 1, 255]),
          Uint8List.fromList([2, 3]),
        ]),
      );
      final file = File('${directory.path}/file');

      await service.downloadFile(
        sftp: sftp,
        remotePath: '/remote/file',
        localPath: file.path,
      );

      expect(await file.readAsBytes(), [0, 1, 255, 2, 3]);
      verify(() => remoteFile.close()).called(1);
    });
    test('reports persisted bytes and accepts the exact byte limit', () async {
      final chunks = [
        Uint8List.fromList([1, 2]),
        Uint8List.fromList([3]),
      ];
      when(() => remoteFile.read())
          .thenAnswer((_) => Stream.fromIterable(chunks));
      final file = File('${directory.path}/file');
      final progress = <int>[];
      await service.downloadFile(
        sftp: sftp,
        remotePath: '/remote/file',
        localPath: file.path,
        maxBytes: 3,
        onProgress: (bytes) async {
          expect(await file.length(), bytes);
          progress.add(bytes);
        },
      );
      expect(progress, [2, 3]);
      expect(await file.readAsBytes(), [1, 2, 3]);
    });

    test('rejects an oversized chunk before writing it', () async {
      when(() => remoteFile.read()).thenAnswer(
        (_) => Stream.fromIterable([
          Uint8List.fromList([1, 2]),
          Uint8List.fromList([3, 4]),
        ]),
      );
      final file = File('${directory.path}/file');
      await expectLater(
        service.downloadFile(
          sftp: sftp,
          remotePath: '/remote/file',
          localPath: file.path,
          maxBytes: 3,
        ),
        throwsA(
          isA<RemoteFileDownloadLimitException>().having(
            (error) => error.byteCount,
            'byteCount',
            4,
          ),
        ),
      );
      expect(await file.readAsBytes(), [1, 2]);
      verify(() => remoteFile.close()).called(1);
    });

    test('does not open a download that is already cancelled', () async {
      final token = RemoteFileDownloadCancelToken()..cancel();
      await expectLater(
        service.downloadFile(
          sftp: sftp,
          remotePath: '/remote/file',
          localPath: '${directory.path}/file',
          cancelToken: token,
        ),
        throwsA(isA<RemoteFileDownloadCancelledException>()),
      );
      verifyNever(() => sftp.open(any()));
    });

    test('closes a handle opened after cancellation', () async {
      final opened = Completer<SftpFile>();
      when(() => sftp.open('/remote/file')).thenAnswer((_) => opened.future);
      final token = RemoteFileDownloadCancelToken();
      final download = service.downloadFile(
        sftp: sftp,
        remotePath: '/remote/file',
        localPath: '${directory.path}/file',
        cancelToken: token,
      );
      final expectation = expectLater(
        download,
        throwsA(isA<RemoteFileDownloadCancelledException>()),
      );
      token.cancel();
      opened.complete(remoteFile);
      await expectation;
      verify(() => remoteFile.close()).called(1);
      verifyNever(() => remoteFile.read());
    });

    test(
      'cancellation closes the remote handle once and stops writes',
      () async {
        final token = RemoteFileDownloadCancelToken();
        when(() => remoteFile.read()).thenAnswer(
          (_) => Stream.fromIterable([
            Uint8List.fromList([1]),
            Uint8List.fromList([2]),
          ]),
        );
        final file = File('${directory.path}/file');
        await expectLater(
          service.downloadFile(
            sftp: sftp,
            remotePath: '/remote/file',
            localPath: file.path,
            cancelToken: token,
            onProgress: (_) => token.cancel(),
          ),
          throwsA(isA<RemoteFileDownloadCancelledException>()),
        );
        expect(await file.readAsBytes(), [1]);
        token.cancel();
        verify(() => remoteFile.close()).called(1);
      },
    );

    test('does not report success until remote closure succeeds', () async {
      final closing = Completer<void>();
      final closeStarted = Completer<void>();
      when(() => remoteFile.read()).thenAnswer((_) => const Stream.empty());
      when(remoteFile.close).thenAnswer((_) {
        closeStarted.complete();
        return closing.future;
      });
      final failure = SftpStatusError(SftpStatusCode.failure, 'close failed');
      var completed = false;
      final download = service
          .downloadFile(
            sftp: sftp,
            remotePath: '/remote/file',
            localPath: '${directory.path}/file',
          )
          .whenComplete(() => completed = true);
      final expectation = expectLater(download, throwsA(same(failure)));
      await closeStarted.future;
      expect(completed, isFalse);
      closing.completeError(failure);
      await expectation;
      verify(remoteFile.close).called(1);
    });

    for (final operation in ['write', 'close']) {
      test('closes both handles when local $operation fails', () async {
        final localFile = _MockLocalFile();
        final localHandle = _MockRandomAccessFile();
        final chunk = Uint8List.fromList([1, 2, 3]);
        final failure = FileSystemException('$operation failed');
        when(() => remoteFile.read()).thenAnswer((_) => Stream.value(chunk));
        when(() => localFile.open(mode: FileMode.write))
            .thenAnswer((_) async => localHandle);
        when(() => localHandle.writeFrom(chunk)).thenAnswer((_) async {
          if (operation == 'write') throw failure;
          return localHandle;
        });
        when(localHandle.close).thenAnswer((_) async {
          if (operation == 'close') throw failure;
        });
        await IOOverrides.runZoned(
          () => expectLater(
            service.downloadFile(
              sftp: sftp,
              remotePath: '/remote/file',
              localPath: '${directory.path}/file',
            ),
            throwsA(same(failure)),
          ),
          createFile: (_) => localFile,
        );
        verify(localHandle.close).called(1);
        verify(remoteFile.close).called(1);
      });
    }

    group('upload progress', () {
      setUpAll(() {
        registerFallbackValue(SftpFileOpenMode.read);
        registerFallbackValue(SftpFileAttrs());
        registerFallbackValue(Uint8List(0));
      });

      setUp(() {
        when(() => sftp.stat('/remote/file', followLink: false))
            .thenThrow(SftpStatusError(SftpStatusCode.noSuchFile, 'missing'));
        when(() => sftp.remove('/remote/file')).thenAnswer((_) async {});
        when(() => sftp.open('/remote/file', mode: any(named: 'mode')))
            .thenAnswer((_) async => remoteFile);
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((_) async {});
        when(() => sftp.setStat('/remote/file', any()))
            .thenAnswer((_) async {});
      });

      test(
        'revoked helper writes no bytes after SFTP open returns late',
        () async {
          final gate = Completer<SftpFile>();
          when(() => sftp.open('/remote/file', mode: any(named: 'mode')))
              .thenAnswer((_) => gate.future);
          var approved = true;
          final upload = service.uploadBytes(
            sftp: sftp,
            remotePath: '/remote/file',
            bytes: Uint8List(4),
            beforeWrite: () {
              if (!approved) throw StateError('revoked');
            },
          );
          approved = false;
          gate.complete(remoteFile);
          await expectLater(upload, throwsStateError);
          verifyNever(
            () => remoteFile.writeBytes(any(), offset: any(named: 'offset')),
          );
          verify(remoteFile.close).called(1);
        },
      );

      test(
        'stream failure after an acknowledged write keeps the original',
        () async {
          final host = _ReplaceSftp({
            '/remote/file': [7, 8, 9],
          });
          final acknowledged = Completer<void>();
          Stream<List<int>> failingStream() async* {
            yield [1, 2];
            await acknowledged.future;
            throw const FileSystemException('read failed');
          }

          await expectLater(
            service.uploadStream(
              sftp: host,
              remotePath: '/remote/file',
              stream: failingStream(),
              onProgress: (bytes) {
                expect(bytes, 2);
                expect(host.files['/remote/file'], [7, 8, 9]);
                acknowledged.complete();
              },
            ),
            throwsA(isA<FileSystemException>()),
          );
          expect(acknowledged.isCompleted, isTrue);
          expect(host.truncated, isEmpty);
          expect(host.files, {
            '/remote/file': [7, 8, 9],
          });
          expect(host.directories, isEmpty);
        },
      );

      test('only a clean close publishes a streamed replacement', () async {
        final host =
            _ReplaceSftp({
                '/remote/file': [7, 8, 9],
              })
              ..posixRename = false
              ..failClose = true;
        Future<void> upload() => service.uploadStream(
          sftp: host,
          remotePath: '/remote/file',
          stream: Stream.value([1]),
        );
        await expectLater(upload(), throwsA(isA<FileSystemException>()));
        expect(host.files, {
          '/remote/file': [7, 8, 9],
        });
        expect(host.directories, isEmpty);

        host.failClose = false;
        await upload();
        expect(host.truncated, isEmpty);
        expect(host.files, {
          '/remote/file': [1],
        });
        expect(host.modes['/remote/file'], remoteUploadFileMode.value);
        expect(host.directories, isEmpty);
      });

      test(
        'a replacement refuses an in-place fallback if staging fails',
        () async {
          final host =
              _ReplaceSftp({
                  '/remote/file': [7],
                })
                ..mkdirFailure = SftpStatusError(
                  SftpStatusCode.permissionDenied,
                  'denied',
                );
          await expectLater(
            service.uploadStream(
              sftp: host,
              remotePath: '/remote/file',
              stream: Stream.value([1]),
            ),
            throwsA(isA<RemoteFileRefusedException>()),
          );
          expect(host.files, {
            '/remote/file': [7],
          });
        },
      );

      test('splits one oversized chunk and reports cumulative bytes', () async {
        const chunk = RemoteFileService.uploadChunkBytes;
        final bytes = Uint8List(chunk * 2 + 10);
        final reported = <int>[];

        await service.uploadBytes(
          sftp: sftp,
          remotePath: '/remote/file',
          bytes: bytes,
          onProgress: reported.add,
        );

        expect(reported, [chunk, chunk * 2, chunk * 2 + 10]);
        final writes = verify(
          () => remoteFile.writeBytes(
            captureAny(),
            offset: captureAny(named: 'offset'),
          ),
        ).captured;
        expect(writes, hasLength(6));
        expect(writes[1], 0);
        expect(writes[3], chunk);
        expect(writes[5], chunk * 2);
        expect((writes[4] as Uint8List).length, 10);
      });

      test('reports each source chunk once when they are small', () async {
        final reported = <int>[];

        await service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable([
            [1, 2, 3],
            [4, 5],
          ]),
          onProgress: reported.add,
        );

        expect(reported, [3, 5]);
        verify(() => remoteFile.close()).called(1);
      });

      test(
        'serializes progress callbacks in offset order while pipelining writes',
        () async {
          final progressEvents = <String>[];
          final firstWrite = Completer<void>();
          var writesStarted = 0;
          when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
              .thenAnswer((invocation) async {
                writesStarted++;
                if (invocation.namedArguments[#offset] == 0) {
                  await firstWrite.future;
                }
              });

          final upload = service.uploadStream(
            sftp: sftp,
            remotePath: '/remote/file',
            stream: Stream.fromIterable([
              [1],
              [2],
            ]),
            onProgress: (uploadedBytes) async {
              progressEvents.add('start $uploadedBytes');
              await Future<void>.delayed(Duration.zero);
              progressEvents.add('end $uploadedBytes');
            },
          );

          await Future<void>.delayed(Duration.zero);
          // Second chunk is pipelined without waiting for chunk 1 to settle.
          expect(writesStarted, 2);
          // Progress must not advance past the still-in-flight first chunk.
          expect(progressEvents, isEmpty);

          firstWrite.complete();
          await upload;

          expect(progressEvents, ['start 1', 'end 1', 'start 2', 'end 2']);
        },
      );

      test('pipelines multiple 64 KiB chunks concurrently in flight', () async {
        var inFlight = 0;
        var maxInFlight = 0;
        final gates = <Completer<void>>[];
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((_) {
              inFlight++;
              if (inFlight > maxInFlight) maxInFlight = inFlight;
              final gate = Completer<void>();
              gates.add(gate);
              return gate.future.whenComplete(() => inFlight--);
            });

        final chunk = Uint8List(64 * 1024);
        final upload = service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable(List.filled(6, chunk)),
        );

        await Future<void>.delayed(Duration.zero);
        expect(maxInFlight, greaterThanOrEqualTo(4));
        expect(gates.length, 6);

        for (final gate in gates) {
          gate.complete();
        }
        await upload;
        verify(() => remoteFile.close()).called(1);
      });

      test('cancels pipelined upload cleanly when onProgress throws', () async {
        final secondWrite = Completer<void>();
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((invocation) async {
              if (invocation.namedArguments[#offset] != 0) {
                await secondWrite.future;
              }
            });

        final upload = service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable([
            [1, 2],
            [3, 4],
          ]),
          onProgress: (_) => throw StateError('cancelled by user'),
        );

        secondWrite.complete();
        await expectLater(upload, throwsStateError);
        verify(() => remoteFile.close()).called(1);
      });

      test('bounds outstanding window across >32 chunks when first write is delayed', () async {
        final firstWrite = Completer<void>();
        var writesStarted = 0;
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((invocation) async {
              writesStarted++;
              if (invocation.namedArguments[#offset] == 0) {
                await firstWrite.future;
              }
            });

        final reported = <int>[];
        final chunk = Uint8List(10);
        final upload = service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable(List.filled(40, chunk)),
          onProgress: reported.add,
        );

        await pumpEventQueue();
        expect(writesStarted, 32);
        expect(reported, isEmpty);

        firstWrite.complete();
        await upload;

        expect(writesStarted, 40);
        expect(reported, [for (var i = 1; i <= 40; i++) i * 10]);
        verify(() => remoteFile.close()).called(1);
      });

      test('bounds outstanding window across >32 chunks when async onProgress is slow', () async {
        var writesStarted = 0;
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((_) async {
              writesStarted++;
            });

        final firstProgress = Completer<void>();
        final reported = <int>[];
        final chunk = Uint8List(10);
        final upload = service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable(List.filled(40, chunk)),
          onProgress: (bytes) async {
            if (bytes == 10) {
              await firstProgress.future;
            }
            reported.add(bytes);
          },
        );

        await pumpEventQueue();
        expect(writesStarted, 32);
        expect(reported, isEmpty);

        firstProgress.complete();
        await upload;

        expect(writesStarted, 40);
        expect(reported, [for (var i = 1; i <= 40; i++) i * 10]);
        verify(() => remoteFile.close()).called(1);
      });

      test('waits before dispatching a 1 MiB slice when 1.5 MiB is already in flight', () async {
        var inFlightBytes = 0;
        var maxInFlightBytes = 0;
        final gates = <Completer<void>>[];
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((invocation) {
              final data = invocation.positionalArguments.single as Uint8List;
              inFlightBytes += data.length;
              if (inFlightBytes > maxInFlightBytes) {
                maxInFlightBytes = inFlightBytes;
              }
              final gate = Completer<void>();
              gates.add(gate);
              return gate.future.whenComplete(() {
                inFlightBytes -= data.length;
              });
            });

        final upload = service.uploadStream(
          sftp: sftp,
          remotePath: '/remote/file',
          stream: Stream.fromIterable([
            Uint8List(768 * 1024),
            Uint8List(768 * 1024),
            Uint8List(1024 * 1024),
          ]),
        );

        await pumpEventQueue();
        // First two 768 KiB chunks = 1.5 MiB; the 1 MiB chunk must wait so
        // in-flight bytes never exceed the 2 MiB budget.
        expect(gates.length, 2);
        expect(inFlightBytes, 1536 * 1024);

        gates[0].complete();
        await pumpEventQueue();
        // 768 KiB + 1 MiB = 1.75 MiB <= 2 MiB, so the 3rd chunk dispatches.
        expect(gates.length, 3);
        expect(maxInFlightBytes, lessThanOrEqualTo(2 * 1024 * 1024));

        gates[1].complete();
        gates[2].complete();
        await upload;
        verify(() => remoteFile.close()).called(1);
      });

      test(
        'dispatches a single slice larger than the byte budget when idle',
        () async {
          const smallBudgetService = RemoteFileService(
            maxInFlightUploadBytes: 512 * 1024,
          );
          final gates = <Completer<void>>[];
          when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
              .thenAnswer((_) {
                final gate = Completer<void>();
                gates.add(gate);
                return gate.future;
              });

          final upload = smallBudgetService.uploadStream(
            sftp: sftp,
            remotePath: '/remote/file',
            stream: Stream.fromIterable([
              Uint8List(1024 * 1024),
              Uint8List(1024 * 1024),
            ]),
          );

          await pumpEventQueue();
          expect(gates.length, 1);

          gates[0].complete();
          await pumpEventQueue();
          expect(gates.length, 2);

          gates[1].complete();
          await upload;
          verify(() => remoteFile.close()).called(1);
        },
      );

      test('bounds write draining and cleanup when onProgress cancels while a sibling write stalls', () async {
        const fastCancelService = RemoteFileService(
          cancelDrainTimeout: Duration(milliseconds: 30),
        );
        final stalledWrite = Completer<void>();
        when(() => remoteFile.writeBytes(any(), offset: any(named: 'offset')))
            .thenAnswer((invocation) async {
              if (invocation.namedArguments[#offset] != 0) {
                await stalledWrite.future;
              }
            });

        await expectLater(
          fastCancelService
              .uploadStream(
                sftp: sftp,
                remotePath: '/remote/file',
                stream: Stream.fromIterable([
                  [1, 2],
                  [3, 4],
                ]),
                onProgress: (_) => throw StateError('cancelled by user'),
              )
              .timeout(const Duration(seconds: 2)),
          throwsStateError,
        );
        verify(() => remoteFile.close()).called(1);

        // Late failure on the abandoned sibling write must not surface unhandled.
        stalledWrite.completeError(StateError('late abandoned write failure'));
        await pumpEventQueue();
      });
    });

    group('replaceFileBytes', () {
      test('a failed save leaves the original file intact', () async {
        final server = _ReplaceSftp({
          '/srv/notes.txt': [1, 2, 3],
        })..writeFailure = SftpStatusError(SftpStatusCode.failure, 'lost');

        await expectLater(
          service.replaceFileBytes(
            sftp: server,
            remotePath: '/srv/notes.txt',
            bytes: Uint8List.fromList([9]),
          ),
          throwsA(isA<SftpStatusError>()),
        );

        expect(server.files, {
          '/srv/notes.txt': [1, 2, 3],
        });
        expect(server.directories, isEmpty);
      });

      test(
        'replaces a symlink target with its metadata without posix-rename',
        () async {
          final server =
              _ReplaceSftp({
                  '/srv/real.txt': [1],
                })
                ..links['/srv/link'] = '/srv/real.txt'
                ..posixRename = false;

          await service.replaceFileBytes(
            sftp: server,
            remotePath: '/srv/link',
            bytes: Uint8List.fromList([9]),
          );

          expect(server.files, {
            '/srv/real.txt': [9],
          });
          expect(server.links, {'/srv/link': '/srv/real.txt'});
          expect(server.truncated, isEmpty);
          expect(server.directories, isEmpty);
          final scratch = server.setStats.first;
          expect(scratch, startsWith('/srv/.monkeyssh-save-'));
          expect(server.setStats, [scratch, '$scratch/new', '$scratch/new']);
        },
      );

      test('writes the copy only inside a 0700 scratch directory', () async {
        for (final ignoresMkdirMode in [false, true]) {
          final server =
              _ReplaceSftp({
                  '/srv/secret': [1],
                })
                ..originalMode = 0x8180
                ..ignoresMkdirMode = ignoresMkdirMode;

          await service.replaceFileBytes(
            sftp: server,
            remotePath: '/srv/secret',
            bytes: Uint8List.fromList([9]),
          );

          expect(server.files, {
            '/srv/secret': [9],
          });
          expect(server.opened.values, [0x41C0]);
          expect(server.modes['/srv/secret'], 0x8180);
          expect(server.directories, isEmpty);
        }
      });

      test('writes in place without a private scratch directory', () async {
        for (final server in [
          _ReplaceSftp({
              '/srv/secret': [1],
            })
            ..mkdirFailure = SftpStatusError(
              SftpStatusCode.permissionDenied,
              'read-only directory',
            ),
          _ReplaceSftp({
              '/srv/secret': [1],
            })
            ..setStatFailure = SftpStatusError(
              SftpStatusCode.permissionDenied,
              'no chmod',
            ),
        ]) {
          await service.replaceFileBytes(
            sftp: server,
            remotePath: '/srv/secret',
            bytes: Uint8List.fromList([9]),
          );

          expect(server.files, {
            '/srv/secret': [9],
          });
          expect(server.opened.keys, ['/srv/secret']);
          expect(server.truncated, ['/srv/secret']);
          expect(server.directories, isEmpty);
        }
      });

      test('saves a 250-byte name without posix-rename', () async {
        final path = '/srv/${'n' * 246}.txt';
        final server = _ReplaceSftp({
          path: [1],
        })..posixRename = false;

        await service.replaceFileBytes(
          sftp: server,
          remotePath: path,
          bytes: Uint8List.fromList([9]),
        );

        expect(server.files, {
          path: [9],
        });
        expect(server.truncated, isEmpty);
        expect(server.directories, isEmpty);
      });
    });
  });
}
