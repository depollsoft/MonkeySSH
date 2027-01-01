import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

import 'in_memory_sftp.dart';

/// An [InMemorySftpClient] some distance away: every request takes a round
/// trip, and can be refused by the server or lost with the connection.
///
/// With [roundTrip], requests take that long and are carried out in the order
/// they were sent, as OpenSSH does. With [shuffle], they take a random number
/// of event loop turns instead, so that the server also carries them out of
/// order.
class DistantSftpClient extends Fake implements SftpClient {
  /// Puts [host] at a distance.
  DistantSftpClient(this.host, {this.roundTrip = Duration.zero, this.shuffle});

  /// The host itself, for a look at what is on it.
  final InMemorySftpClient host;

  /// How long a request takes to come back.
  final Duration roundTrip;

  /// Source of random delays.
  final Random? shuffle;

  /// Refuses to open more files than this at a time, with the same generic
  /// failure as a server that ran out of them.
  int? maxOpenFiles;

  /// Breaks off as soon as this many files are open, instead of refusing one.
  int? breaksAtOpenFiles;

  /// What this host makes of a path, for one that takes different names for
  /// the same file. Two paths with the same result are one file.
  String Function(String path)? fold;

  /// Whether plain renames replace a file, as some servers have them do. They
  /// are all that is used on a host without posix-rename.
  bool plainRenameReplaces = false;

  /// Attributes of folders by path, instead of the usual ones.
  final folders = <String, SftpFileAttrs>{};

  /// Files whose requests to open them are never answered.
  final hangingFiles = <String>{};

  /// Answers plain renames with this error when set.
  SftpStatusError? plainRenameFailure;

  /// Refuses every request that names a temporary file of the app.
  bool refusesTemporaryNames = false;

  /// What becomes of requests to remove a file, instead of removing it.
  Future<void> Function()? onRemove;

  /// Errors by path, for every request that names it.
  final failures = <String, SftpError>{};

  /// Called with the number of requests so far, before each is sent.
  void Function(int requests)? onRequest;

  /// Requests sent so far.
  int requests = 0;

  /// Requests under way.
  int pending = 0;

  /// Most requests that were ever under way at the same time.
  int mostPending = 0;

  /// Files open at the moment.
  int openFiles = 0;

  /// Most files that were ever open at the same time.
  int mostOpenFiles = 0;

  final _lost = Completer<Never>()..future.ignore();

  /// Cuts the connection: no request is answered from now on, although the
  /// host still carries out those that had arrived.
  void drop() {
    if (_lost.isCompleted) return;
    // dartssh2 fails every pending request with this once its channel closes.
    _lost.completeError(SftpAbortError('SFTP channel closed'));
  }

  /// The name [path] has on the host.
  String _found(String path) {
    final fold = this.fold;
    if (fold == null) return path;
    final wanted = fold(path);
    return [
      ...host.files.keys,
      ...host.links.keys,
      ...host.directories,
    ].firstWhere((known) => fold(known) == wanted, orElse: () => path);
  }

  Future<void> _travel() async {
    if (shuffle case final random?) {
      for (var turns = random.nextInt(4); turns >= 0; turns--) {
        await Future<void>(() {});
      }
    } else {
      await Future<void>.delayed(roundTrip ~/ 2);
    }
  }

  Future<T> _request<T>(String? path, Future<T> Function() carryOut) async {
    requests++;
    onRequest?.call(requests);
    if (_lost.isCompleted) return _lost.future;
    pending++;
    mostPending = max(mostPending, pending);
    Future<T> answer() async {
      await _travel();
      // The error itself also has to travel back.
      late final T value;
      Object? refusal;
      try {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        if (failures[path] case final failure?) throw failure;
        if (refusesTemporaryNames && path != null && path.contains('/.')) {
          // ignore: only_throw_errors, dartssh2 models protocol errors this way.
          throw SftpStatusError(SftpStatusCode.permissionDenied, 'refused');
        }
        value = await carryOut();
      } on SftpError catch (error) {
        refusal = error;
      }
      await _travel();
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      if (refusal != null) throw refusal;
      return value;
    }

    try {
      return await Future.any([answer(), _lost.future]);
    } finally {
      pending--;
    }
  }

  @override
  Future<String> absolute(String path) =>
      _request(null, () => host.absolute(path));

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) =>
      _request(path, () async {
        if (hangStat) return Completer<SftpFileAttrs>().future;
        final attr = await host.stat(_found(path), followLink: followLink);
        // Two link targets of the same length can have identical lstat
        // metadata. Only resolving the link distinguishes them.
        if (attr.isSymbolicLink) {
          return SftpFileAttrs(
            mode: attr.mode,
            size: host.links[path]?.length,
            modifyTime: 1,
            userID: 1000,
            groupID: 1000,
          );
        }
        if (!attr.isDirectory) return attr;
        if (folders[path] case final attrs?) return attrs;
        return SftpFileAttrs(
          mode: shared && path == '/to'
              ? const SftpFileMode.value(0x41ff)
              : attr.mode,
          userID: path == '/' ? 0 : parentOwner,
        );
      });

  @override
  Future<void> setStat(String path, SftpFileAttrs attrs) =>
      _request(path, () => host.setStat(_found(path), attrs));

  @override
  Future<List<SftpName>> listdir(String path) =>
      _request(path, () => host.listdir(path));

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) =>
      _request(path, () => host.mkdir(path, attrs));

  @override
  Future<void> rmdir(String dirname) => _request(
    dirname,
    () => hangRmdir ? Completer<void>().future : host.rmdir(dirname),
  );

  @override
  Future<void> remove(String filename) =>
      _request(filename, onRemove ?? () => host.remove(_found(filename)));

  Future<void> _plainRename(String oldPath, String newPath) {
    final (from, to) = (_found(oldPath), _found(newPath));
    if (plainRenameReplaces && from != to && host.files.containsKey(from)) {
      host.deleteFile(to);
    }
    return host.renameNoReplace(from, to);
  }

  @override
  Future<void> rename(String oldPath, String newPath) => _request(
    oldPath,
    () => host.posixRename || !plainRenameReplaces
        ? host.rename(_found(oldPath), _found(newPath))
        : _plainRename(oldPath, newPath),
  );

  @override
  Future<void> renameNoReplace(String oldPath, String newPath) =>
      _request(oldPath, () {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        if (plainRenameFailure case final failure?) throw failure;
        return _plainRename(oldPath, newPath);
      });

  bool hardLinks = true;
  bool shared = false;
  int parentOwner = 1000;
  bool hangClose = false;
  bool hangStat = false;
  SftpStatusError? handleStatFailure;
  bool hangLink = false;
  bool loseOpenReply = false;
  void Function()? onClose;
  bool hangRmdir = false;
  Object? hardLinkError;
  int linksAttempted = 0;
  bool ignoresPrivateMode = false;

  @override
  Future<bool> get supportsHardLink async => hardLinks;

  @override
  Future<SftpFile> createPrivateFile(String path) async {
    final file = await open(
      path,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive,
    );
    if (loseOpenReply) {
      await file.close();
      return Future<SftpFile>.error(SftpAbortError('lost'));
    }
    if (!ignoresPrivateMode) host.modes[_found(path)] = 0x180;
    return file;
  }

  @override
  Future<void> hardLink(String source, String target) => _request(
    source,
    () async {
      linksAttempted++;
      if (hangLink) return Completer<void>().future;
      if (hardLinkError case final error?) return Future<void>.error(error);
      final from = _found(source);
      final to = _found(target);
      if (host.files.containsKey(to) ||
          host.links.containsKey(to) ||
          host.directories.contains(to)) {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        throw SftpStatusError(SftpStatusCode.failure, 'exists');
      }
      host.writeFile(to, host.files[from]!, mode: host.modes[from]);
    },
  );

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) => _request(path, () async {
    if (hangingFiles.contains(path)) await Completer<void>().future;
    if (openFiles >= (maxOpenFiles ?? openFiles + 1)) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw SftpStatusError(SftpStatusCode.failure, 'Failure');
    }
    final file = await host.open(_found(path), mode: mode);
    openFiles++;
    if (openFiles == breaksAtOpenFiles) drop();
    mostOpenFiles = max(mostOpenFiles, openFiles);
    return _DistantSftpFile(this, _found(path), file);
  });
}

class _DistantSftpFile extends Fake implements SftpFile {
  _DistantSftpFile(this._client, this._path, this._file);

  final DistantSftpClient _client;
  final String _path;
  final SftpFile _file;
  bool _closed = false;

  Future<T> _request<T>(Future<T> Function() carryOut) =>
      _client._request(null, () {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        if (_closed) throw SftpStatusError(SftpStatusCode.failure, 'Failure');
        return carryOut();
      });

  @override
  Future<SftpFileAttrs> stat() => _request(() {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (_client.handleStatFailure case final failure?) throw failure;
    return _file.stat();
  });

  @override
  Future<void> setStat(SftpFileAttrs attrs) =>
      _request(() => _file.setStat(attrs));

  @override
  Future<Uint8List> readBytes({int? length, int offset = 0}) =>
      _request(() => _file.readBytes(length: length, offset: offset));

  /// Like the real one: a stat, then the content in order.
  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 1024,
    int maxPendingRequests = 0,
  }) async* {
    final size = (await stat()).size ?? 0;
    for (var at = 0; at < size; at += chunkSize) {
      yield await _request(
        () => _file.readBytes(offset: at, length: min(chunkSize, size - at)),
      );
    }
  }

  @override
  Future<void> writeBytes(
    Uint8List data, {
    int offset = 0,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) => _request(() async {
    // A file that was removed while it is open takes writes all the same.
    if (!_client.host.files.containsKey(_path)) return;
    await _file.writeBytes(data, offset: offset);
  });

  @override
  Future<void> close() => _request(() async {
    _closed = true;
    _client.openFiles--;
    await _file.close();
    _client.onClose?.call();
    if (_client.hangClose) await Completer<void>().future;
  });
}
