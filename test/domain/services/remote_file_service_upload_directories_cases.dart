import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

const _home = '/home/demo';
const _parent = '$_home/.cache/monkeyssh';
const _uploads = '$_parent/uploads';
const _directory = 0x4000;
const _file = 0x8000;
const _private = 0x1C0; // 0700

/// In-memory SFTP server that answers requests sent together in one trip.
class _Sftp extends Fake implements SftpClient {
  _Sftp(Map<String, int> modes)
    : modes = {_home: _directory | 0x1ED, '$_home/.cache': _directory | 0x1ED}
        ..addAll(modes);

  /// Mode, including the file type, of every path that exists.
  final Map<String, int> modes;
  final deniedSetStats = <String>{};

  /// A folder that another program removes just before it is restricted.
  String? removedBeforeSetStat;

  /// The requests of each round trip.
  final trips = <List<String>>[];
  Future<void>? _trip;

  List<String> get requests => [for (final trip in trips) ...trip];

  Future<void> _send(String request) {
    final trip = _trip ??= () {
      trips.add([]);
      return Future<void>.delayed(Duration.zero, () => _trip = null);
    }();
    trips.last.add(request);
    return trip;
  }

  Never _fail(int code) {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    throw SftpStatusError(code, 'refused');
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    await _send('stat $path');
    final mode = modes[path];
    if (mode == null) _fail(SftpStatusCode.noSuchFile);
    return SftpFileAttrs(mode: SftpFileMode.value(mode));
  }

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) async {
    await _send('setStat $path');
    if (path == removedBeforeSetStat) {
      removedBeforeSetStat = null;
      modes.remove(path);
    }
    if (!modes.containsKey(path)) _fail(SftpStatusCode.noSuchFile);
    if (deniedSetStats.contains(path)) _fail(SftpStatusCode.permissionDenied);
    modes[path] = modes[path]! & 0xF000 | attrs.mode!.value;
  }

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    await _send('mkdir $path');
    modes[path] = _directory | (attrs?.mode?.value ?? 0x1ED);
  }
}

/// Registers tests for the folders that hold uploaded files.
void registerRemoteFileServiceUploadDirectoriesTests() {
  group('ensureUploadDirectories', () {
    Future<void> ensure(_Sftp sftp, {bool windows = false}) =>
        const RemoteFileService().ensureUploadDirectories(
          sftp,
          parent: _parent,
          directory: _uploads,
          mode: windows ? null : remoteUploadDirectoryMode,
        );

    void expectPrivate(_Sftp sftp) {
      expect(sftp.modes[_parent], _directory | _private);
      expect(sftp.modes[_uploads], _directory | _private);
    }

    Matcher throwsStatus(int code) => throwsA(
      isA<SftpStatusError>().having((error) => error.code, 'code', code),
    );

    test('restricts existing private folders in two round trips', () async {
      final sftp = _Sftp({
        _parent: _directory | _private,
        _uploads: _directory | _private,
      });
      await ensure(sftp);
      expect(sftp.trips, [
        ['stat $_parent', 'stat $_uploads'],
        ['setStat $_parent', 'setStat $_uploads'],
      ]);
      expectPrivate(sftp);
    });

    test('creates both folders privately', () async {
      final sftp = _Sftp({});
      await ensure(sftp);
      expect(sftp.requests.where((request) => request.startsWith('mkdir')), [
        'mkdir $_parent',
        'mkdir $_uploads',
      ]);
      expectPrivate(sftp);
    });

    test('creates only the missing upload folder', () async {
      final sftp = _Sftp({_parent: _directory | _private});
      await ensure(sftp);
      expect(sftp.requests.where((request) => request.startsWith('mkdir')), [
        'mkdir $_uploads',
      ]);
      expectPrivate(sftp);
    });

    for (final path in [_parent, _uploads]) {
      test('refuses a file at $path and leaves its mode alone', () async {
        final sftp = _Sftp({
          _parent: _directory | _private,
          _uploads: _directory | _private,
          path: _file | 0x1A4,
        });
        await expectLater(ensure(sftp), throwsA(isA<Exception>()));
        expect(sftp.requests, isNot(contains('setStat $path')));
        expect(sftp.modes[path], _file | 0x1A4);
      });

      test('fails when restricting $path is denied', () async {
        final sftp = _Sftp({
          _parent: _directory | _private,
          _uploads: _directory | _private,
        })..deniedSetStats.add(path);
        await expectLater(
          ensure(sftp),
          throwsStatus(SftpStatusCode.permissionDenied),
        );
      });
    }

    test('recreates a folder removed before it is restricted', () async {
      final sftp = _Sftp({
        _parent: _directory | _private,
        _uploads: _directory | _private,
      })..removedBeforeSetStat = _uploads;
      await ensure(sftp);
      expect(sftp.requests, contains('mkdir $_uploads'));
      expectPrivate(sftp);
    });

    test('fails once when restricting both folders is denied', () async {
      final sftp = _Sftp({
        _parent: _directory | _private,
        _uploads: _directory | _private,
      })..deniedSetStats.addAll([_parent, _uploads]);
      await expectLater(
        ensure(sftp),
        throwsStatus(SftpStatusCode.permissionDenied),
      );
    });

    test('checks Windows folders without setting a mode', () async {
      final sftp = _Sftp({
        _parent: _directory | 0x1FF,
        _uploads: _directory | 0x1FF,
      });
      await ensure(sftp, windows: true);
      expect(sftp.trips, [
        ['stat $_parent', 'stat $_uploads'],
      ]);
    });

    test('restores permissions loosened between uploads', () async {
      final sftp = _Sftp({});
      await ensure(sftp);
      sftp.modes[_uploads] = _directory | 0x1FF;
      await ensure(sftp);
      expectPrivate(sftp);
    });

    for (final loosened in [0x1ED /* 0755 */, 0x1F8 /* 0770 */]) {
      test('restricts a parent others can enter before checking the '
          'upload folder (${loosened.toRadixString(8)})', () async {
        final sftp = _Sftp({
          _parent: _directory | loosened,
          _uploads: _directory | loosened,
        });
        await ensure(sftp);
        expect(sftp.trips.skip(1), [
          ['stat $_parent'],
          ['setStat $_parent'],
          ['stat $_uploads'],
          ['setStat $_uploads'],
        ]);
        expectPrivate(sftp);
      });
    }
  });
}
