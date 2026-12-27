import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

import '../../helpers/in_memory_sftp.dart';

const _path = '/home/demo/new.png';
const _other = '/home/demo/other.png';

/// Records each request in the order it is sent, and can refuse some of them.
class _LoggedSftp extends InMemorySftpClient {
  final log = <String>[];
  Object? openFailure;
  Object? pathSetStatFailure;
  Object? handleSetStatFailure;

  /// Holds back the reply to a mode change on an open file.
  Completer<void>? handleSetStatGate;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) {
    log.add('lstat');
    return super.stat(path, followLink: followLink);
  }

  @override
  Future<String> absolute(String path) {
    log.add('realpath');
    return super.absolute(path);
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    final exclusive = mode.flag & SftpFileOpenMode.exclusive.flag != 0;
    log.add(exclusive ? 'create' : 'open');
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (openFailure case final failure?) throw failure;
    return _LoggedFile(this, await super.open(path, mode: mode));
  }

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) async {
    log.add('setstat');
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (pathSetStatFailure case final failure?) throw failure;
    return super.setStat(path, attrs);
  }

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) {
    log.add('mkdir');
    return super.mkdir(path, attrs);
  }

  @override
  Future<void> rmdir(String dirname) {
    log.add('rmdir');
    return super.rmdir(dirname);
  }

  @override
  Future<void> rename(String oldPath, String newPath) {
    log.add('rename');
    return super.rename(oldPath, newPath);
  }

  @override
  Future<void> remove(String filename) {
    log.add('remove $filename');
    return super.remove(filename);
  }
}

class _LoggedFile extends Fake implements SftpFile {
  _LoggedFile(this.server, this.file);

  final _LoggedSftp server;
  final SftpFile file;

  @override
  Future<void> setStat(SftpFileAttrs attrs) async {
    server.log.add('fsetstat');
    await server.handleSetStatGate?.future;
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (server.handleSetStatFailure case final failure?) throw failure;
    return file.setStat(attrs);
  }

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) {
    server.log.add('write');
    return file.writeBytes(data, offset: offset);
  }

  @override
  Future<void> close() {
    server.log.add('close');
    return file.close();
  }
}

void registerRemoteFileServiceNewUploadTests() {
  group('uploading a new file', () {
    const service = RemoteFileService(
      cancelDrainTimeout: Duration(milliseconds: 20),
    );
    late _LoggedSftp sftp;

    setUp(() => sftp = _LoggedSftp());

    Future<void> upload({
      bool expectNew = true,
      bool applyPrivateMode = true,
      Stream<List<int>>? stream,
      void Function(int)? onProgress,
    }) => service.uploadStream(
      sftp: sftp,
      remotePath: _path,
      stream: stream ?? Stream.value([1, 2, 3]),
      expectNew: expectNew,
      applyPrivateMode: applyPrivateMode,
      onProgress: onProgress,
    );

    test('sends the private mode ahead of the content', () async {
      await upload();
      expect(sftp.log, ['create', 'fsetstat', 'write', 'close']);
      expect(sftp.files[_path], [1, 2, 3]);
      expect(sftp.modes[_path], remoteUploadFileMode.value);
      expect(sftp.modeAtFirstWrite[_path], remoteUploadFileMode.value);
    });

    test('looks for an existing file first unless told not to', () async {
      await upload(expectNew: false);
      expect(sftp.log, ['lstat', 'create', 'fsetstat', 'write', 'close']);
      expect(sftp.modes[_path], remoteUploadFileMode.value);
    });

    test('changes no mode when the host has none', () async {
      await upload(applyPrivateMode: false);
      expect(sftp.log, ['create', 'write', 'close']);
    });

    test('uploadBytes passes the hint on', () async {
      await service.uploadBytes(
        sftp: sftp,
        remotePath: _path,
        bytes: Uint8List.fromList([4]),
        expectNew: true,
      );
      expect(sftp.log.first, 'create');
      expect(sftp.files[_path], [4]);
    });

    test('is not done until the private mode is confirmed', () async {
      final gate = sftp.handleSetStatGate = Completer<void>();
      var done = false;
      final result = upload().whenComplete(() => done = true);
      await pumpEventQueue();
      expect(sftp.log, ['create', 'fsetstat', 'write']);
      expect(done, isFalse);
      gate.complete();
      await result;
      expect(sftp.log.last, 'close');
      expect(sftp.modes[_path], remoteUploadFileMode.value);
    });

    final occupied = <String, void Function(_LoggedSftp)>{
      'a file': (server) => server.writeFile(_path, [9], mode: 0x1A4),
      'a symlink': (server) {
        server
          ..writeFile(_other, [9], mode: 0x1A4)
          ..links[_path] = _other;
      },
      'a dangling symlink': (server) => server.links[_path] = _other,
      'a folder': (server) => server.directories.add(_path),
    };
    for (final MapEntry(key: name, value: occupy) in occupied.entries) {
      test('gives the same result when $name is already there', () async {
        Future<(_LoggedSftp, Object?)> run({required bool expectNew}) async {
          sftp = _LoggedSftp();
          occupy(sftp);
          Object? failure;
          try {
            await upload(expectNew: expectNew);
          } on Object catch (error) {
            failure = error;
          }
          return (sftp, failure);
        }

        final (plain, plainFailure) = await run(expectNew: false);
        final (hinted, hintedFailure) = await run(expectNew: true);
        expect(hinted.files, plain.files);
        expect(hinted.modes, plain.modes);
        expect(hinted.links, plain.links);
        expect(hinted.directories, plain.directories);
        expect('$hintedFailure', '$plainFailure');
        expect(
          plainFailure,
          name == 'a folder' ? isA<RemoteFileRefusedException>() : isNull,
        );
        // The failed attempt is the only extra request.
        List<String> requests(_LoggedSftp server) => [
          for (final entry in server.log) entry.split(' ').first,
        ];
        expect(requests(hinted), ['create', ...requests(plain)]);
      });
    }

    for (final code in [
      SftpStatusCode.noSuchFile,
      SftpStatusCode.permissionDenied,
      SftpStatusCode.failure,
    ]) {
      test('reports open error $code and removes nothing', () async {
        final failure = SftpStatusError(code, 'refused');
        sftp.openFailure = failure;
        await expectLater(upload(), throwsA(same(failure)));
        expect(sftp.log, ['create', 'lstat', 'create']);
      });
    }

    test('does not try again when the connection is lost', () async {
      final failure = SSHStateError('closed');
      sftp.openFailure = failure;
      await expectLater(upload(), throwsA(same(failure)));
      expect(sftp.log, ['create']);
    });

    test('sets the mode by path if the host cannot on an open file', () async {
      sftp.handleSetStatFailure = SftpStatusError(
        SftpStatusCode.opUnsupported,
        'unsupported',
      );
      await upload();
      expect(sftp.log, ['create', 'fsetstat', 'write', 'close', 'setstat']);
      expect(sftp.modes[_path], remoteUploadFileMode.value);
    });

    test('removes the file if it cannot be made private', () async {
      sftp.handleSetStatFailure = SftpStatusError(
        SftpStatusCode.opUnsupported,
        'unsupported',
      );
      final failure = sftp.pathSetStatFailure = SftpStatusError(
        SftpStatusCode.permissionDenied,
        'denied',
      );
      await expectLater(upload(), throwsA(same(failure)));
      expect(sftp.log.last, 'remove $_path');
      expect(sftp.files, isEmpty);
    });

    test('closes and removes the file if the mode reply is lost', () async {
      final failure = sftp.handleSetStatFailure = SSHStateError('closed');
      await expectLater(upload(), throwsA(same(failure)));
      expect(sftp.log, [
        'create',
        'fsetstat',
        'write',
        'close',
        'remove $_path',
      ]);
    });

    for (final cancelled in [false, true]) {
      final cause = cancelled ? 'cancel' : 'write failure';
      test('a $cause does not wait for the mode reply', () async {
        sftp.writeFile(_other, [9]);
        final gate = sftp.handleSetStatGate = Completer<void>();
        final failure = StateError(cause);
        if (!cancelled) sftp.writeFailure = failure;
        await expectLater(
          upload(onProgress: cancelled ? (_) => throw failure : null),
          throwsA(same(failure)),
        );
        expect(sftp.log, [
          'create',
          'fsetstat',
          'write',
          'close',
          'remove $_path',
        ]);
        expect(sftp.files.keys, [_other]);
        // A late error on the abandoned request must not surface unhandled.
        gate.completeError(SSHStateError('closed'));
        await pumpEventQueue();
      });
    }
  });
}
