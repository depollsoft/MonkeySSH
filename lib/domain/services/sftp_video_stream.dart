import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import 'diagnostics_log_service.dart';
import 'remote_file_service.dart';

/// A video that a player reads over HTTP from this device.
abstract interface class RemoteVideoSource {
  /// Address for the player. It changes when [restart] or [reconnect] runs.
  Uri get uri;

  /// Size of the whole video in bytes.
  int get sizeBytes;

  /// Holds what went wrong once the host stops answering, and null while it
  /// answers. What the player has buffered still plays after a failure.
  ValueListenable<Object?> get failure;

  /// Local copy of the video, whole only while [isComplete] is set.
  File get localFile;

  /// Whether [localFile] holds the whole video.
  bool get isComplete;

  /// Fetches the parts of the video that are still missing and returns
  /// [localFile]. [onProgress] gets the bytes held so far.
  Future<File> complete({
    void Function(int bytes)? onProgress,
    RemoteFileDownloadCancelToken? cancelToken,
  });

  /// Whether the rest of the video, from the fraction [from] on, arrives in
  /// time to play it for [remaining] without a stop.
  bool keepsUp({required double from, required Duration remaining});

  /// Fetches everything from the fraction [from] on. Completes as soon as
  /// [keepsUp] holds and fetches on after that. A later call, [close] or
  /// [stopLoadingAhead] ends it with a [RemoteFileDownloadCancelledException].
  Future<void> loadAhead({required double from, required Duration remaining});

  /// Ends [loadAhead], for a player that went elsewhere in the video.
  void stopLoadingAhead();

  /// Whether the player can still reach [uri]. iOS takes a listening socket
  /// away from an app that it suspends.
  Future<bool> isServing();

  /// Serves again, at a new [uri]. The caller waits for one [restart] or
  /// [reconnect] before the next.
  Future<void> restart();

  /// Continues with [sftp] after a [failure], keeping what was fetched.
  Future<void> reconnect(SftpClient sftp);

  /// Stops serving. [localFile] stays, for the caller to delete.
  Future<void> close();
}

/// The video on the host is no longer the one that was opened.
class RemoteVideoChangedException implements Exception {
  /// Creates the exception.
  const RemoteVideoChangedException();

  @override
  String toString() => 'The video changed on the host';
}

/// Plays a remote video while it loads: a web server on the loopback
/// interface answers the player's range requests from SFTP.
///
/// The player asks for the index of the video and then for the part being
/// watched, wherever in the file they are, so nothing else has to arrive
/// first. Every block that is fetched goes to [localFile], so a part is
/// fetched once, seeking back is immediate and [complete] only fetches what
/// is missing.
class SftpVideoStream implements RemoteVideoSource {
  SftpVideoStream._(
    this._sftp,
    this._remotePath,
    this._remoteFile,
    this._disk,
    this._stallTimeout,
    this._mimeType,
    this._modifyTime, {
    required this.localFile,
    required this.sizeBytes,
  });

  /// Opens [remotePath] and starts serving it. [localFile] is created; the
  /// caller deletes it after [close].
  ///
  /// Throws [RemoteFileDownloadLimitException] for a video over [maxBytes].
  /// The host counts as gone when requests are waiting and none is answered
  /// for [stallTimeout], so a slow connection that still moves is left alone.
  static Future<SftpVideoStream> open({
    required SftpClient sftp,
    required String remotePath,
    required File localFile,
    required int maxBytes,
    String? mimeType,
    Duration stallTimeout = const Duration(seconds: 30),
  }) async {
    final remoteFile = await _openRemote(sftp, remotePath, stallTimeout);
    RandomAccessFile? disk;
    try {
      final attrs = await remoteFile.stat().timeout(stallTimeout);
      final size = attrs.size ?? 0;
      if (size <= 0) {
        // dartssh2 errors do not implement Exception or Error.
        // ignore: only_throw_errors
        throw SftpError('The host reports no size');
      }
      if (size > maxBytes) throw RemoteFileDownloadLimitException(size);
      await localFile.parent.create(recursive: true);
      disk = await localFile.open(mode: FileMode.write);
      final stream = SftpVideoStream._(
        sftp,
        remotePath,
        remoteFile,
        disk,
        stallTimeout,
        mimeType,
        attrs.modifyTime,
        localFile: localFile,
        sizeBytes: size,
      );
      await stream._bind();
      // A video starts with its index, or ends with it.
      stream
        .._readAhead(0)
        .._readAhead(max(0, stream._blockCount - _tailBlocks));
      return stream;
    } on Object {
      remoteFile.close().ignore();
      await disk?.close();
      if (disk != null) await localFile.delete();
      rethrow;
    }
  }

  static Future<SftpFile> _openRemote(
    SftpClient sftp,
    String path,
    Duration timeout,
  ) {
    final file = sftp.open(path);
    return file.timeout(
      timeout,
      onTimeout: () {
        // The handle may still come, after nobody wants it.
        file.then((file) => file.close()).ignore();
        throw TimeoutException('SFTP open', timeout);
      },
    );
  }

  static const _blockBytes = 64 * 1024;

  /// Blocks requested ahead of a player, about 1 MiB. Players ask for 64 KiB
  /// at a time and wait for each reply, so without this every request would
  /// cost a round trip. Much more would delay the reply after a seek.
  static const _readAheadBlocks = 16;
  static const _tailBlocks = 4;
  static const _exportBlocks = 32;

  @override
  final File localFile;

  @override
  final int sizeBytes;

  final String _remotePath;
  final Duration _stallTimeout;
  final String? _mimeType;
  final int? _modifyTime;
  final RandomAccessFile _disk;
  SftpClient _sftp;
  SftpFile _remoteFile;

  late final _token = base64Url.encode(
    List.generate(24, (_) => Random.secure().nextInt(256)),
  );
  late final _stored = List.filled(_blockCount, false);
  var _storedBlocks = 0;

  /// Requests under way. Each ends with the reason once the host is lost.
  final _fetching = <int, Completer<Uint8List>>{};
  final _players = <Completer<Object?>>{};
  HttpServer? _server;
  late int _port;
  Future<void> _diskQueue = Future.value();
  Timer? _stallTimer;

  /// Time spent with a request under way, and what the last ones brought.
  final _busy = Stopwatch();
  final _arrivals = <({Duration at, int bytes})>[];
  static const _measuredBlocks = 48;
  var _fill = 0;
  var _generation = 0;
  var _closed = false;

  int get _blockCount => (sizeBytes + _blockBytes - 1) ~/ _blockBytes;

  final _failure = ValueNotifier<Object?>(null);

  @override
  ValueListenable<Object?> get failure => _failure;

  /// The client this stream reads through.
  SftpClient get sftp => _sftp;

  @override
  bool get isComplete => _storedBlocks == _blockCount;

  @override
  Uri get uri => Uri(
    scheme: 'http',
    host: InternetAddress.loopbackIPv4.address,
    port: _port,
    // Players also look at the file extension.
    pathSegments: [_token, 'video${_extensionFor(_remotePath)}'],
  );

  static String _extensionFor(String remotePath) =>
      RegExp(r'\.[A-Za-z0-9]{1,5}$').stringMatch(remotePath) ?? '';

  Future<void> _bind() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      return;
    }
    _server = server;
    _port = server.port;
    server.listen((request) => unawaited(_handle(request)), onError: (_) {});
  }

  @override
  Future<bool> isServing() async {
    if (_closed) return false;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _port,
        timeout: const Duration(seconds: 1),
      );
      socket.destroy();
      return true;
    } on SocketException {
      return false;
    }
  }

  @override
  Future<void> restart() async {
    _disconnectPlayers();
    final server = _server;
    await _bind();
    await server?.close(force: true);
  }

  @override
  Future<void> reconnect(SftpClient sftp) async {
    final file = await _openRemote(sftp, _remotePath, _stallTimeout);
    try {
      final attrs = await file.stat().timeout(_stallTimeout);
      if (attrs.size != sizeBytes || attrs.modifyTime != _modifyTime) {
        throw const RemoteVideoChangedException();
      }
      if (_closed) throw const RemoteFileDownloadCancelledException();
    } on Object {
      file.close().ignore();
      rethrow;
    }
    // Replies to the old handle no longer count.
    _generation++;
    _endFetches(const RemoteFileDownloadCancelledException());
    _fetching.clear();
    _stallTimer?.cancel();
    _busy.stop();
    _arrivals.clear();
    _remoteFile.close().ignore();
    _sftp = sftp;
    _remoteFile = file;
    _failure.value = null;
    await restart();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _generation++;
    _stallTimer?.cancel();
    _busy.stop();
    _endFetches(const RemoteFileDownloadCancelledException());
    _disconnectPlayers();
    _remoteFile.close().ignore();
    await _server?.close(force: true);
    await _onDisk(_disk.close);
    _failure.dispose();
  }

  void _disconnectPlayers() {
    for (final player in _players.toList()) {
      if (!player.isCompleted) player.complete();
    }
  }

  void _endFetches(Object error) {
    for (final fetch in _fetching.values) {
      if (!fetch.isCompleted) fetch.completeError(error);
    }
  }

  void _fail(Object error, int generation) {
    if (_closed || generation != _generation || _failure.value != null) return;
    _stallTimer?.cancel();
    DiagnosticsLogService.instance.warning(
      'sftp.preview',
      'video_stream_failed',
      fields: {'errorType': error.runtimeType},
    );
    _busy.stop();
    _endFetches(error);
    _failure.value = error;
    _disconnectPlayers();
  }

  // One request waits at a time on a RandomAccessFile, so take turns.
  Future<T> _onDisk<T>(Future<T> Function() action) {
    final result = _diskQueue.then((_) => action());
    _diskQueue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  void _watchForStall() {
    _stallTimer?.cancel();
    if (_fetching.isEmpty || _closed) return;
    final generation = _generation;
    _stallTimer = Timer(
      _stallTimeout,
      () => _fail(TimeoutException('SFTP read', _stallTimeout), generation),
    );
  }

  int _blockLength(int index) =>
      min(_blockBytes, sizeBytes - index * _blockBytes);

  Future<Uint8List> _block(int index) {
    if (_stored[index]) {
      return _onDisk(() async {
        await _disk.setPosition(index * _blockBytes);
        return _disk.read(_blockLength(index));
      });
    }
    return _fetching[index]?.future ?? _fetch(index);
  }

  Future<Uint8List> _fetch(int index) {
    final generation = _generation;
    final failure = _failure.value;
    if (failure != null) return Future.error(failure);
    final idle = _fetching.isEmpty;
    // A block that was only read ahead has nobody waiting for its error.
    final fetch = _fetching[index] = Completer()..future.ignore();
    unawaited(_read(index, generation, fetch));
    if (idle) {
      _busy.start();
      _watchForStall();
    }
    return fetch.future;
  }

  Future<void> _read(
    int index,
    int generation,
    Completer<Uint8List> fetch,
  ) async {
    try {
      final length = _blockLength(index);
      final chunks = BytesBuilder(copy: false);
      await for (final chunk in _remoteFile.read(
        offset: index * _blockBytes,
        length: length,
      )) {
        chunks.add(chunk);
        // A slow host may take longer than the timeout for a whole block.
        if (generation == _generation && _failure.value == null) {
          _watchForStall();
        }
      }
      final bytes = chunks.takeBytes();
      if (generation != _generation) {
        throw const RemoteFileDownloadCancelledException();
      }
      if (bytes.length != length) throw const RemoteVideoChangedException();
      await _onDisk(() async {
        if (_closed) throw const RemoteFileDownloadCancelledException();
        await _disk.setPosition(index * _blockBytes);
        await _disk.writeFrom(bytes);
      });
      if (generation == _generation) {
        _stored[index] = true;
        _storedBlocks++;
        _arrivals.add((at: _busy.elapsed, bytes: length));
        if (_arrivals.length > _measuredBlocks) _arrivals.removeAt(0);
      }
      if (!fetch.isCompleted) fetch.complete(bytes);
    } on Object catch (error) {
      _fail(error, generation);
      if (!fetch.isCompleted) fetch.completeError(error);
    } finally {
      if (generation == _generation) {
        _fetching.remove(index);
        if (_fetching.isEmpty) _busy.stop();
        _watchForStall();
      }
    }
  }

  /// Requests [count] blocks from [first] on that are not here yet.
  void _readAhead(int first, [int count = _readAheadBlocks]) {
    if (_failure.value != null || _closed) return;
    for (var i = first; i < min(first + count, _blockCount); i++) {
      if (!_stored[i] && !_fetching.containsKey(i)) _fetch(i);
    }
  }

  @override
  Future<File> complete({
    void Function(int bytes)? onProgress,
    RemoteFileDownloadCancelToken? cancelToken,
  }) async {
    var next = 0;
    var held = 0;
    Future<void> worker() async {
      while (next < _blockCount) {
        cancelToken?.throwIfCancelled();
        final index = next++;
        if (!_stored[index]) await _block(index);
        held += _blockLength(index);
        onProgress?.call(held);
      }
    }

    // eagerError stops at the first failure; the other workers then fail on
    // their next block.
    await Future.wait([
      for (var i = 0; i < _exportBlocks; i++) worker(),
    ], eagerError: true);
    cancelToken?.throwIfCancelled();
    await _onDisk(_disk.flush);
    // The parts may have come minutes apart, so make sure that they belong to
    // one file. The host reports whole seconds, so a video rewritten with the
    // same size within the second it was last changed goes unnoticed. So does
    // any rewrite with the same size on a host that reports no time at all.
    if (_failure.value case final failure?) {
      // ignore: only_throw_errors, dartssh2 models protocol errors this way.
      throw failure;
    }
    final generation = _generation;
    final SftpFileAttrs attrs;
    try {
      attrs = await _remoteFile.stat().timeout(_stallTimeout);
    } on Object catch (error) {
      // Lets the next try reconnect.
      _fail(error, generation);
      rethrow;
    }
    if (attrs.size != sizeBytes || attrs.modifyTime != _modifyTime) {
      throw const RemoteVideoChangedException();
    }
    return localFile;
  }

  int _blockAt(double fraction) =>
      (fraction * _blockCount).floor().clamp(0, _blockCount - 1);

  @override
  bool keepsUp({required double from, required Duration remaining}) {
    var missing = 0;
    for (var i = _blockAt(from); i < _blockCount; i++) {
      if (!_stored[i]) missing += _blockLength(i);
    }
    if (missing == 0) return true;
    // Too little has arrived to tell.
    if (_arrivals.length < 8) return false;
    final elapsed = _arrivals.last.at - _arrivals.first.at;
    final bytes = _arrivals.skip(1).fold(0, (sum, item) => sum + item.bytes);
    // A connection seldom keeps its best speed, so leave a margin.
    return missing * elapsed.inMicroseconds * 1.25 <=
        bytes * remaining.inMicroseconds;
  }

  @override
  Future<void> loadAhead({required double from, required Duration remaining}) {
    final fill = ++_fill;
    final ready = Completer<void>();
    var next = _blockAt(from);
    Future<void> worker() async {
      while (next < _blockCount) {
        if (fill != _fill || _closed) {
          throw const RemoteFileDownloadCancelledException();
        }
        final index = next++;
        if (!_stored[index]) await _block(index);
        if (!ready.isCompleted && keepsUp(from: from, remaining: remaining)) {
          ready.complete();
        }
      }
    }

    Future.wait([
          for (var i = 0; i < _readAheadBlocks; i++) worker(),
        ], eagerError: true)
        .then<void>(
          (_) {
            if (!ready.isCompleted) ready.complete();
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!ready.isCompleted) ready.completeError(error, stackTrace);
          },
        )
        .ignore();
    return ready.future;
  }

  @override
  void stopLoadingAhead() => _fill++;

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      if (segments.length != 2 || segments.first != _token) {
        response.statusCode = HttpStatus.notFound;
        return await response.close();
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        return await response.close();
      }
      final header = request.headers.value(HttpHeaders.rangeHeader);
      final range = header == null ? null : parseByteRange(header, sizeBytes);
      if (range != null && range.start >= sizeBytes) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */$sizeBytes',
        );
        return await response.close();
      }
      final start = range?.start ?? 0;
      final end = range?.end ?? sizeBytes;
      if (range != null) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${end - 1}/$sizeBytes',
        );
      }
      response.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..set(HttpHeaders.cacheControlHeader, 'no-store')
        ..set(
          HttpHeaders.contentTypeHeader,
          _mimeType ?? 'application/octet-stream',
        );
      response
        ..contentLength = end - start
        ..persistentConnection = false;
      if (request.method == 'HEAD') return await response.close();
      await _send(await response.detachSocket(), start, end);
    } on Object {
      // The player went away, or the host did, which [failure] reports.
      response.close().ignore();
    }
  }

  // HttpResponse hides a player that hangs up, and would read the rest of the
  // video for nobody. The socket tells, so write to it directly.
  Future<void> _send(Socket socket, int start, int end) async {
    final gone = Completer<Object?>();
    void hangUp([Object? _, StackTrace? _]) {
      if (!gone.isCompleted) gone.complete();
    }

    _players.add(gone);
    socket.done.then(hangUp, onError: hangUp).ignore();
    final incoming = socket.listen((_) {}, onError: hangUp, onDone: hangUp);
    try {
      var offset = start;
      while (offset < end && !gone.isCompleted && !_closed) {
        final index = offset ~/ _blockBytes;
        // Players that read at once share what is requested ahead.
        _readAhead(index, max(2, _readAheadBlocks ~/ _players.length));
        final bytes = await Future.any<Object?>([_block(index), gone.future]);
        if (bytes is! Uint8List) break;
        final from = offset - index * _blockBytes;
        final to = min(bytes.length, end - index * _blockBytes);
        socket.add(Uint8List.sublistView(bytes, from, to));
        offset += to - from;
        // Waits while the player has enough.
        await Future.any<Object?>([socket.flush(), gone.future]);
      }
      if (!gone.isCompleted) {
        await Future.any<Object?>([socket.close(), gone.future]);
      }
    } finally {
      _players.remove(gone);
      await incoming.cancel();
      socket.destroy();
    }
  }
}

/// The part of [size] bytes that a `Range` header asks for, with [end]
/// exclusive. A start at or past [size] cannot be satisfied. Null means that
/// the header does not apply and the whole file is the answer, as it is for
/// more than one range.
({int start, int end})? parseByteRange(String header, int size) {
  final match = RegExp(r'^bytes=\s*(\d{0,15})\s*-\s*(\d{0,15})\s*$')
      .firstMatch(header.trim());
  if (match == null) return null;
  final first = match[1]!.isEmpty ? null : int.parse(match[1]!);
  final last = match[2]!.isEmpty ? null : int.parse(match[2]!);
  if (first == null) {
    if (last == null) return null;
    // The last [last] bytes; none at all cannot be satisfied.
    return last == 0
        ? (start: size, end: size)
        : (start: max(0, size - last), end: size);
  }
  if (last != null && last < first) return null;
  return (start: first, end: last == null ? size : min(last + 1, size));
}
