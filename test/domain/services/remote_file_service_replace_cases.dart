import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

import '../../helpers/in_memory_sftp.dart';

const _path = '/home/demo/notes.txt';
const _group = ['close', 'chown', 'chmod'];
const _upToWrite = [
  ['lstat'],
  ['mkdir'],
  ['restrict'],
  ['open'],
  ['write'],
];

class _Request {
  _Request(this.name, this.answer);

  final String name;
  final Future<void> Function() answer;
}

/// Holds every request until the test answers it, so that requests sent
/// together show up as one round trip.
class _HeldSftp extends InMemorySftpClient {
  List<_Request> held = [];

  /// Errors to answer with, by request name.
  final failures = <String, Object>{};

  /// A refusal of the staged rename after a non-atomic move aside.
  Object? installFailure;

  /// Requests that are never answered.
  final hanging = <String>{};

  /// Answers requests that arrive together last to first.
  bool reversed = false;

  Future<T> request<T>(String name, Future<T> Function() run) {
    final reply = Completer<T>();
    held.add(
      _Request(name, () async {
        try {
          // ignore: only_throw_errors, dartssh2 models protocol errors this way.
          if (failures[name] case final failure?) throw failure;
          reply.complete(await run());
        } on Object catch (error, stackTrace) {
          reply.completeError(error, stackTrace);
        }
      }),
    );
    return reply.future;
  }

  /// Answers everything until [save] is done, one round trip at a time.
  /// Requests nobody waited for stay in [held].
  Future<List<List<String>>> drive(Future<void> save) async {
    var done = false;
    save.whenComplete(() => done = true).ignore();
    final trips = <List<String>>[];
    while (true) {
      await pumpEventQueue();
      if (done) return trips;
      final trip = held;
      held = [];
      if (trip.every((request) => hanging.contains(request.name))) {
        fail('The save waits for ${[for (final r in trip) r.name]}');
      }
      trips.add([for (final request in trip) request.name]);
      for (final request in reversed ? trip.reversed : trip) {
        if (!hanging.contains(request.name)) await request.answer();
      }
    }
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) => request(
    followLink ? 'guard' : 'lstat',
    () => super.stat(path, followLink: followLink),
  );

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) =>
      request('mkdir', () => super.mkdir(path, attrs));

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) {
    final name = attrs.userID != null
        ? 'chown'
        : path.endsWith('/new')
        ? 'chmod'
        : 'restrict';
    return request(name, () async {
      await super.setStat(path, attrs);
      // As on a real host, a change of owner clears setuid and setgid.
      if (name == 'chown') modes[path] = modes[path]! & 0x3FF;
    });
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) => request(
    mode.flag & SftpFileOpenMode.truncate.flag == 0 ? 'open' : 'truncate',
    () async => _HeldFile(this, await super.open(path, mode: mode)),
  );

  @override
  Future<void> rename(String oldPath, String newPath) => request(
    'rename',
    () async {
      if (oldPath.endsWith('/new') && !files.containsKey(newPath)) {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        if (installFailure case final failure?) throw failure;
      }
      await super.rename(oldPath, newPath);
    },
  );

  @override
  Future<void> remove(String filename) =>
      request('remove', () => super.remove(filename));

  @override
  Future<void> rmdir(String dirname) =>
      request('rmdir', () => super.rmdir(dirname));
}

class _HeldFile extends Fake implements SftpFile {
  _HeldFile(this.server, this.file);

  final _HeldSftp server;
  final SftpFile file;

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) => server.request('write', () => file.writeBytes(data, offset: offset));

  @override
  Future<void> close() => server.request('close', file.close);
}

void registerRemoteFileServiceReplaceTests() {
  group('replacing a file', () {
    const service = RemoteFileService();
    final denied = SftpStatusError(SftpStatusCode.permissionDenied, 'denied');
    final diskFull = SftpStatusError(SftpStatusCode.failure, 'disk full');
    late _HeldSftp sftp;

    setUp(() => sftp = _HeldSftp()..writeFile(_path, [1, 2, 3], mode: 0x1E8));

    /// Saves over the file and checks its size first, as the editor does.
    Future<void> save() => service.replaceFileBytes(
      sftp: sftp,
      remotePath: _path,
      bytes: Uint8List.fromList([9]),
      beforeReplace: () async {
        final current = await sftp.stat(_path);
        if (current.size != 3) throw const FormatException('changed');
      },
    );

    void expectUntouched() {
      expect(sftp.files, {
        _path: [1, 2, 3],
      });
      expect(sftp.modes[_path], 0x1E8);
      expect(sftp.directories, {'/', sftp.home});
    }

    void expectSaved({int mode = 0x1E8}) {
      expect(sftp.files, {
        _path: [9],
      });
      expect(sftp.modes[_path], mode);
    }

    test('takes eight round trips and leaves the folder removal', () async {
      final result = save();
      expect(await sftp.drive(result), [
        ..._upToWrite,
        _group,
        ['guard'],
        ['rename'],
      ]);
      await result;
      expectSaved();
      expect(sftp.held.single.name, 'rmdir');
      await sftp.held.single.answer();
      expect(sftp.directories, {'/', sftp.home});
    });

    test('an upload over a file shares the round trip too', () async {
      final result = service.uploadBytes(
        sftp: sftp,
        remotePath: _path,
        bytes: Uint8List.fromList([9]),
      );
      expect(await sftp.drive(result), [
        ..._upToWrite,
        ['close', 'chown', 'chmod'],
        ['rename'],
      ]);
      await result;
      expectSaved(mode: remoteUploadFileMode.value);
    });

    test('a failed close wins over a refused owner', () async {
      sftp.failures.addAll({
        'close': diskFull,
        'chown': denied,
        'chmod': denied,
        'guard': denied,
      });
      for (final reversed in [false, true]) {
        sftp.reversed = reversed;
        final result = save();
        final trips = await sftp.drive(result);
        await expectLater(result, throwsA(same(diskFull)));
        expect(trips, [
          ..._upToWrite,
          _group,
          ['remove'],
          ['rmdir'],
        ]);
        expectUntouched();
      }
    });

    for (final refused in ['chown', 'chmod']) {
      test('a refused $refused writes in place after a new check', () async {
        sftp.failures[refused] = denied;
        final result = save();
        expect(await sftp.drive(result), [
          ..._upToWrite,
          _group,
          ['guard'],
          [refused],
          ['guard'],
          ['truncate'],
          ['write'],
          ['close'],
          ['remove'],
          ['rmdir'],
        ]);
        await result;
        expectSaved();
        expect(sftp.directories, {'/', sftp.home});
      });
    }

    test(
      'a change seen by the first check prevents the in-place write',
      () async {
        sftp.failures['chown'] = denied;
        var checks = 0;
        final result = service.replaceFileBytes(
          sftp: sftp,
          remotePath: _path,
          bytes: Uint8List.fromList([9]),
          beforeReplace: () async {
            await sftp.stat(_path);
            // The file looks unchanged again by the second check.
            if (++checks == 1) throw const FormatException('changed');
          },
        );
        final trips = await sftp.drive(result);
        await expectLater(result, throwsFormatException);
        expect(checks, 1);
        expect(trips.expand((trip) => trip), isNot(contains('truncate')));
        expectUntouched();
      },
    );

    test('the in-place write heeds its own check, not the first', () async {
      sftp.failures['chown'] = denied;
      // Another program writes right after the first check is answered.
      var checks = 0;
      final result = service.replaceFileBytes(
        sftp: sftp,
        remotePath: _path,
        bytes: Uint8List.fromList([9]),
        beforeReplace: () async {
          await sftp.stat(_path);
          if (++checks == 2) throw const FormatException('changed');
        },
      );
      final trips = await sftp.drive(result);
      await expectLater(result, throwsFormatException);
      expect(checks, 2);
      expect(trips.expand((trip) => trip), isNot(contains('truncate')));
      expectUntouched();
    });

    test('a file changed meanwhile is not replaced', () async {
      sftp.writeFile(_path, [1, 2, 3, 4]);
      final result = save();
      final trips = await sftp.drive(result);
      await expectLater(result, throwsFormatException);
      expect(trips, [
        ..._upToWrite,
        _group,
        ['guard'],
        ['remove'],
        ['rmdir'],
      ]);
      expect(sftp.files, {
        _path: [1, 2, 3, 4],
      });
      expect(sftp.directories, {'/', sftp.home});
    });

    test('a check that throws at once still removes the copy', () async {
      final result = service.replaceFileBytes(
        sftp: sftp,
        remotePath: _path,
        bytes: Uint8List.fromList([9]),
        beforeReplace: () => throw const FormatException('cancelled'),
      );
      await sftp.drive(result);
      await expectLater(result, throwsFormatException);
      expectUntouched();
    });

    test('a host edit during a delayed close prevents replacement', () async {
      // A concurrent check would see the old size before the close finishes.
      sftp
        ..reversed = true
        ..afterClose = (path) {
          if (path.endsWith('/new')) sftp.writeFile(_path, [7, 8, 9, 10]);
        };
      final result = save();
      final trips = await sftp.drive(result);
      await expectLater(result, throwsFormatException);
      expect(trips.expand((trip) => trip), isNot(contains('rename')));
      expect(sftp.files, {
        _path: [7, 8, 9, 10],
      });
      expect(sftp.directories, {'/', sftp.home});
    });

    for (final change in ['chown', 'chmod']) {
      test('a refused $change while open does not force truncation', () async {
        sftp
          ..reversed = true
          ..failures[change] = denied
          ..afterClose = (_) => sftp.failures.remove(change);
        final result = save();
        final trips = await sftp.drive(result);
        await result;
        expect(trips.expand((trip) => trip), isNot(contains('truncate')));
        expect(trips.last, ['rename']);
        expectSaved();
      });
    }

    test('a refused install restores the file moved aside', () async {
      sftp
        ..posixRename = false
        ..installFailure = denied;
      final result = save();
      await sftp.drive(result);
      await expectLater(result, throwsA(same(denied)));
      expectUntouched();
    });

    test('replies in any order give the same result', () async {
      sftp.reversed = true;
      final result = save();
      await sftp.drive(result);
      await result;
      expectSaved();
    });

    for (final last in _group) {
      test('does not check the target before $last is answered', () async {
        final result = save();
        for (var trip = 0; trip < _upToWrite.length; trip++) {
          await pumpEventQueue();
          await sftp.held.removeLast().answer();
        }
        await pumpEventQueue();
        expect(sftp.held.map((r) => r.name), isNot(contains('guard')));
        final waiting = sftp.held.singleWhere((r) => r.name == last);
        for (final request in [...sftp.held]) {
          if (request != waiting) await request.answer();
        }
        sftp.held.clear();
        await pumpEventQueue();
        expect(sftp.held, isEmpty);
        await waiting.answer();
        expect(await sftp.drive(result), [
          ['guard'],
          ['rename'],
        ]);
        await result;
        expectSaved();
      });
    }

    for (final bits in [0x800, 0x400]) {
      test('keeps mode bit ${bits.toRadixString(8)} on any server', () async {
        sftp
          ..reversed = true
          ..writeFile(_path, [1, 2, 3], mode: bits | 0x1ED);
        final result = save();
        expect(await sftp.drive(result), [
          ..._upToWrite,
          for (final request in _group) [request],
          ['guard'],
          ['rename'],
        ]);
        await result;
        expectSaved(mode: bits | 0x1ED);
      });
    }

    test('one at a time, a failed close still sends nothing more', () async {
      sftp
        ..writeFile(_path, [1, 2, 3], mode: 0x9ED)
        ..failures['close'] = diskFull;
      final result = save();
      final trips = await sftp.drive(result);
      await expectLater(result, throwsA(same(diskFull)));
      expect(trips.skip(_upToWrite.length), [
        ['close'],
        ['remove'],
        ['rmdir'],
      ]);
      expect(sftp.files[_path], [1, 2, 3]);
    });

    test('a lost connection leaves the original alone', () async {
      final lost = SSHStateError('closed');
      sftp.failures.addAll({
        for (final name in [..._group, 'remove', 'rmdir']) name: lost,
      });
      final result = save();
      final trips = await sftp.drive(result);
      await expectLater(result, throwsA(same(lost)));
      expect(
        trips.expand((trip) => trip),
        isNot(anyOf(contains('rename'), contains('truncate'))),
      );
      expect(sftp.files[_path], [1, 2, 3]);
    });

    test('a save does not wait for a folder removal that hangs', () async {
      sftp.hanging.add('rmdir');
      final result = save();
      await sftp.drive(result);
      await result;
      expectSaved();
    });

    // A StateError is not an Exception, which cleanup normally rethrows.
    for (final failure in [denied, StateError('broken')]) {
      test('a late ${failure.runtimeType} from the removal is quiet', () async {
        sftp.failures['rmdir'] = failure;
        final result = save();
        await sftp.drive(result);
        await result;
        await sftp.held.single.answer();
        await pumpEventQueue();
        expectSaved();
      });
    }

    test('checks again when the host cannot rename over a file', () async {
      sftp.posixRename = false;
      final result = save();
      expect(await sftp.drive(result), [
        ..._upToWrite,
        _group,
        ['guard'],
        ['rename'],
        ['guard'],
        ['rename'],
        ['rename'],
        ['remove'],
      ]);
      await result;
      expectSaved();
      expect(sftp.held.single.name, 'rmdir');
    });

    test('that second check can still stop the save', () async {
      sftp
        ..posixRename = false
        ..onRefusedRename = (_, _) => sftp.writeFile(_path, [7]);
      final result = save();
      await sftp.drive(result);
      await expectLater(result, throwsFormatException);
      expect(sftp.files, {
        _path: [7],
      });
      expect(sftp.directories, {'/', sftp.home});
    });
  });
}
