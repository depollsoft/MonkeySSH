import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/sftp_video_stream.dart';

import '../../helpers/in_memory_sftp.dart';

const _path = '/home/demo/clip.mp4';
const _block = 64 * 1024;

/// Records each read, and can hold or fail the ones that follow.
class _HostSftp extends InMemorySftpClient {
  final reads = <int>[];
  int waiting = 0;
  int mostWaiting = 0;
  Completer<void>? hold;
  Completer<void>? holdOpen;

  /// Time between two replies, which arrive one after the other.
  Duration? pace;
  Future<void> _line = Future.value();
  Object? readFailure;
  Object? statFailure;

  /// Sends each read in this many replies, [pace] apart.
  int pieces = 1;
  int closedFiles = 0;

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    await holdOpen?.future;
    return _HostFile(this, await super.open(path, mode: mode));
  }
}

class _HostFile extends Fake implements SftpFile {
  _HostFile(this._host, this._file);

  final _HostSftp _host;
  final SftpFile _file;

  @override
  Future<SftpFileAttrs> stat() async {
    // ignore: only_throw_errors, dartssh2 models protocol errors this way.
    if (_host.statFailure case final failure?) throw failure;
    return _file.stat();
  }

  @override
  Future<Uint8List> readBytes({int? length, int offset = 0}) async {
    final bytes = BytesBuilder();
    await read(length: length, offset: offset).forEach(bytes.add);
    return bytes.takeBytes();
  }

  Future<Uint8List> _reply(int? length, int offset) async {
    _host
      ..reads.add(offset)
      ..mostWaiting = max(_host.mostWaiting, ++_host.waiting);
    try {
      if (_host.pace case final pace?) {
        await (_host._line = _host._line.then((_) => Future.delayed(pace)));
      }
      await (_host.hold?.future ?? Future<void>.delayed(Duration.zero));
      if (_host.readFailure case final failure?) {
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        throw failure;
      }
      return await _file.readBytes(length: length, offset: offset);
    } finally {
      _host.waiting--;
    }
  }

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) async* {
    final bytes = await _reply(length, offset);
    final size = (bytes.length / _host.pieces).ceil();
    for (var at = 0; at < bytes.length; at += size) {
      if (at > 0) await Future<void>.delayed(_host.pace!);
      yield Uint8List.sublistView(bytes, at, min(at + size, bytes.length));
    }
  }

  @override
  Future<void> close() async => _host.closedFiles++;
}

Future<void> _until(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 10)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late _HostSftp host;
  late Directory folder;
  late Uint8List video;
  late SftpVideoStream stream;
  late HttpClient client;
  late bool closed;

  File localFile() => File('${folder.path}/cache/clip.mp4');

  Future<SftpVideoStream> open({
    int maxBytes = 100 * 1024 * 1024,
    Duration stallTimeout = const Duration(seconds: 30),
  }) => SftpVideoStream.open(
    sftp: host,
    remotePath: _path,
    localFile: localFile(),
    maxBytes: maxBytes,
    mimeType: 'video/mp4',
    stallTimeout: stallTimeout,
  );

  setUp(() async {
    final random = Random(7);
    video = Uint8List.fromList(
      List.generate(40 * _block + 123, (_) => random.nextInt(256)),
    );
    host = _HostSftp()..writeFile(_path, video);
    folder = Directory.systemTemp.createTempSync('sftp-video-stream-test-');
    client = HttpClient()..findProxy = (_) => 'DIRECT';
    stream = await open();
    closed = false;
  });

  tearDown(() async {
    client.close(force: true);
    if (!closed) await stream.close();
    folder.deleteSync(recursive: true);
  });

  Future<({int status, HttpHeaders headers, Uint8List bytes})> fetch({
    String? range,
    String method = 'GET',
    Uri? uri,
  }) async {
    final request = await client.openUrl(method, uri ?? stream.uri);
    if (range != null) request.headers.set('range', range);
    final response = await request.close();
    final bytes = BytesBuilder();
    await response.forEach(bytes.add);
    return (
      status: response.statusCode,
      headers: response.headers,
      bytes: bytes.takeBytes(),
    );
  }

  group('ranges', () {
    test('answers like a web server', () async {
      final size = video.length;
      final random = Random(3);
      final ranges = {
        'bytes=0-1': (0, 2),
        'bytes=0-': (0, size),
        'bytes=${size - 1}-': (size - 1, size),
        'bytes=-5': (size - 5, size),
        'bytes=-${size + 9}': (0, size),
        'bytes=10-${size + 99}': (10, size),
        'bytes=${_block - 1}-$_block': (_block - 1, _block + 1),
      };
      for (var i = 0; i < 40; i++) {
        final start = random.nextInt(size);
        final last = start + random.nextInt(size - start);
        ranges['bytes=$start-$last'] = (start, last + 1);
      }
      for (final MapEntry(:key, :value) in ranges.entries) {
        final (start, end) = value;
        final reply = await fetch(range: key);
        expect(reply.status, 206, reason: key);
        expect(reply.headers.contentLength, end - start, reason: key);
        expect(
          reply.headers.value('content-range'),
          'bytes $start-${end - 1}/$size',
        );
        expect(reply.bytes, Uint8List.sublistView(video, start, end));
      }
    });

    test('serves the whole video without a usable range', () async {
      for (final range in [null, 'bytes=9-2', 'bytes=0-1,5-6', 'lines=1-2']) {
        final reply = await fetch(range: range);
        expect(reply.status, 200, reason: range);
        expect(reply.headers.contentLength, video.length);
        expect(reply.headers.value('accept-ranges'), 'bytes');
        expect(reply.headers.value('cache-control'), 'no-store');
        expect(reply.headers.contentType?.mimeType, 'video/mp4');
        expect(reply.bytes, video);
      }
    });

    test('refuses a range past the end', () async {
      for (final range in ['bytes=${video.length}-', 'bytes=-0']) {
        final reply = await fetch(range: range);
        expect(reply.status, 416, reason: range);
        expect(reply.headers.value('content-range'), 'bytes */${video.length}');
        expect(reply.bytes, isEmpty);
      }
    });

    test('HEAD has headers only, and nothing can be written', () async {
      final head = await fetch(method: 'HEAD');
      expect(head.status, 200);
      expect(head.headers.contentLength, video.length);
      expect(head.bytes, isEmpty);
      expect((await fetch(method: 'PUT')).status, 405);
    });
  });

  test('only answers on loopback to whoever has the address', () async {
    final uri = stream.uri;
    expect(uri.host, '127.0.0.1');
    expect(uri.path, endsWith('.mp4'));
    expect(uri.toString(), isNot(contains('demo')));
    for (final path in ['/', '/video.mp4', '/wrong/video.mp4', _path]) {
      expect((await fetch(uri: uri.replace(path: path))).status, 404);
    }
    final other = await SftpVideoStream.open(
      sftp: host,
      remotePath: _path,
      localFile: File('${folder.path}/other.mp4'),
      maxBytes: video.length,
    );
    expect(other.uri.pathSegments.first, isNot(uri.pathSegments.first));
    await other.close();
  });

  test('a small request reads ahead, and nothing is read twice', () async {
    await _until(() => host.waiting == 0);
    final before = host.reads.length;
    await fetch(range: 'bytes=${20 * _block}-${20 * _block + 9}');
    await _until(() => host.waiting == 0);
    expect(host.reads.skip(before), [for (var i = 20; i < 36; i++) i * _block]);
    await fetch();
    await fetch();
    expect(host.reads.toSet(), hasLength(host.reads.length));
    expect(host.reads, hasLength(41));
    expect(stream.isComplete, isTrue);
    expect(localFile().readAsBytesSync(), video);
  });

  test('a player that hangs up stops the reads', () async {
    video = Uint8List(400 * _block);
    host.writeFile(_path, video);
    final big = await SftpVideoStream.open(
      sftp: host,
      remotePath: _path,
      localFile: File('${folder.path}/big.mp4'),
      maxBytes: video.length,
    );
    await _until(() => host.waiting == 0);
    host.reads.clear();
    final socket = await Socket.connect(big.uri.host, big.uri.port);
    final first = Completer<void>();
    final subscription = socket.listen((_) {
      if (!first.isCompleted) first.complete();
    });
    addTearDown(subscription.cancel);
    socket.write('GET ${big.uri.path} HTTP/1.1\r\nHost: x\r\n\r\n');
    await first.future;
    // The player has enough: it stops reading, and so does the stream.
    subscription.pause();
    var last = -1;
    while (last != host.reads.length) {
      last = host.reads.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(last, lessThan(250));
    expect(host.mostWaiting, lessThanOrEqualTo(2 * 16 + 4));
    socket.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(host.reads.length, lessThanOrEqualTo(last + 32));
    await big.close();
  });

  group('complete', () {
    test('fetches only what is missing', () async {
      await fetch(range: 'bytes=0-9');
      await _until(() => host.waiting == 0);
      final held = <int>[];
      final file = await stream.complete(onProgress: held.add);
      expect(file.readAsBytesSync(), video);
      expect(host.reads, hasLength(41));
      expect(held.last, video.length);
      expect([...held]..sort(), held);
      expect(host.mostWaiting, lessThanOrEqualTo(32 + 20));
    });

    test('stops when cancelled and can run again', () async {
      final token = RemoteFileDownloadCancelToken();
      final download = stream.complete(
        cancelToken: token,
        onProgress: (_) => token.cancel(),
      );
      await expectLater(
        download,
        throwsA(isA<RemoteFileDownloadCancelledException>()),
      );
      expect((await stream.complete()).readAsBytesSync(), video);
    });

    test('never joins parts of two versions of the file', () async {
      await fetch(range: 'bytes=0-9');
      await _until(() => host.waiting == 0);
      host
        ..now += 60
        ..writeFile(_path, Uint8List(video.length));
      await expectLater(
        stream.complete(),
        throwsA(isA<RemoteVideoChangedException>()),
      );
    });

    test('can reconnect when the host is lost at the end', () async {
      await stream.complete();
      final failure = SftpAbortError('SFTP channel closed');
      host.statFailure = failure;
      await expectLater(stream.complete(), throwsA(failure));
      expect(stream.failure.value, failure);
      host.statFailure = null;
      await stream.reconnect(host);
      expect((await stream.complete()).readAsBytesSync(), video);
      expect(host.reads, hasLength(41));
    });

    test('works while a player reads', () async {
      final results = await Future.wait([
        fetch().then((reply) => reply.bytes),
        stream.complete().then((file) => file.readAsBytes()),
        fetch(range: 'bytes=99-').then((reply) => reply.bytes),
      ]);
      expect(results[0], video);
      expect(results[1], video);
      expect(results[2], Uint8List.sublistView(video, 99));
      expect(host.reads, hasLength(41));
    });
  });

  group('a lost host', () {
    test('is reported, and a new client carries on', () async {
      await fetch(range: 'bytes=0-9');
      await _until(() => host.waiting == 0);
      final fetched = host.reads.length;
      host.readFailure = SftpAbortError('SFTP channel closed');
      await expectLater(
        fetch(range: 'bytes=${30 * _block}-'),
        throwsA(anything),
      );
      expect(stream.failure.value, isA<SftpAbortError>());
      await expectLater(stream.complete(), throwsA(isA<SftpAbortError>()));
      // What is already here still plays.
      expect(
        (await fetch(range: 'bytes=0-9')).bytes,
        Uint8List.sublistView(video, 0, 10),
      );

      final next = _HostSftp()..writeFile(_path, video);
      await stream.reconnect(next);
      expect(stream.failure.value, isNull);
      expect(stream.sftp, next);
      expect((await fetch()).bytes, video);
      expect(next.reads.length, lessThanOrEqualTo(41 - fetched + 4));
      expect(host.closedFiles, 1);
    });

    test('that is slow but answers is left alone', () async {
      await stream.close();
      host.pace = const Duration(milliseconds: 30);
      const limit = Duration(milliseconds: 400);
      stream = await open(stallTimeout: limit);
      final watch = Stopwatch()..start();
      // The last of these waits for far longer than the limit.
      expect((await stream.complete()).readAsBytesSync(), video);
      expect(watch.elapsed, greaterThan(limit * 2));
      expect(stream.failure.value, isNull);
    });

    test('that needs long for every block is left alone', () async {
      await stream.close();
      host
        ..pieces = 8
        ..pace = const Duration(milliseconds: 60)
        // One block of the small video takes about 0.5 s.
        ..writeFile(_path, video = Uint8List.sublistView(video, 0, _block));
      stream = await open(stallTimeout: const Duration(milliseconds: 250));
      expect((await fetch()).bytes, video);
      expect(stream.failure.value, isNull);
    });

    test('that goes silent is noticed', () async {
      await stream.close();
      host.hold = Completer<void>();
      stream = await open(stallTimeout: const Duration(milliseconds: 300));
      final export = expectLater(
        stream.complete(),
        throwsA(isA<TimeoutException>()),
      );
      await expectLater(fetch(), throwsA(anything));
      expect(stream.failure.value, isA<TimeoutException>());
      // Nobody is left waiting for a reply that never comes.
      await export;
      host.hold!.complete();
    });

    test('with another file in its place is not continued', () async {
      host.readFailure = SftpAbortError('SFTP channel closed');
      await expectLater(stream.complete(), throwsA(anything));
      final next = _HostSftp()
        ..now += 60
        ..writeFile(_path, video);
      await expectLater(
        stream.reconnect(next),
        throwsA(isA<RemoteVideoChangedException>()),
      );
      expect(next.closedFiles, 1);
      expect(stream.failure.value, isNotNull);
    });

    test('whose file shrinks fails instead of sending wrong bytes', () async {
      await _until(() => host.waiting == 0);
      host.writeFile(_path, Uint8List(25 * _block));
      await expectLater(fetch(), throwsA(anything));
      expect(stream.failure.value, isA<RemoteVideoChangedException>());
    });
  });

  test('restart serves the same video at a new address', () async {
    final before = stream.uri;
    expect(await stream.isServing(), isTrue);
    await stream.restart();
    expect(stream.uri, isNot(before));
    expect((await fetch()).bytes, video);
    await expectLater(fetch(uri: before), throwsA(isA<SocketException>()));
  });

  test('a restart that fails can be tried again', () async {
    await IOOverrides.runZoned(
      () => expectLater(stream.restart(), throwsA(isA<SocketException>())),
      serverSocketBind: (
        address,
        port, {
        backlog = 0,
        v6Only = false,
        shared = false,
      }) => throw const SocketException('No sockets left'),
    );
    await stream.restart();
    expect((await fetch()).bytes, video);
  });

  group('loading ahead', () {
    test('waits until the rest arrives in time, then goes on', () async {
      await stream.close();
      host
        ..reads.clear()
        ..pace = const Duration(milliseconds: 20);
      stream = await open();
      // The 41 blocks take about 820 ms.
      expect(
        stream.keepsUp(from: 0, remaining: const Duration(seconds: 60)),
        isFalse,
        reason: 'nothing has arrived to measure',
      );
      await stream.loadAhead(
        from: 0,
        remaining: const Duration(milliseconds: 500),
      );
      expect(stream.isComplete, isFalse);
      expect(host.reads.length, greaterThan(16));
      expect(
        stream.keepsUp(from: 0, remaining: const Duration(milliseconds: 1)),
        isFalse,
      );
      await _until(() => stream.isComplete);
      expect(stream.keepsUp(from: 0, remaining: Duration.zero), isTrue);
      expect(host.reads, hasLength(41));
    });

    test('ends when the player goes elsewhere', () async {
      await stream.close();
      host
        ..reads.clear()
        ..pace = const Duration(milliseconds: 20);
      stream = await open();
      final ended = expectLater(
        stream.loadAhead(from: 0.5, remaining: Duration.zero),
        throwsA(isA<RemoteFileDownloadCancelledException>()),
      );
      stream.stopLoadingAhead();
      await ended;
      await _until(() => host.waiting == 0);
      expect(host.reads.length, lessThan(41));
    });
  });

  test('close ends every reply and the server', () async {
    host.hold = Completer<void>();
    final pending = fetch(range: 'bytes=${30 * _block}-');
    final ended = expectLater(pending, throwsA(anything));
    await _until(() => host.reads.contains(30 * _block));
    closed = true;
    await stream.close();
    await ended;
    host.hold!.complete();
    expect(await stream.isServing(), isFalse);
    expect(host.closedFiles, 1);
    // Leaves the file to the caller.
    expect(localFile().existsSync(), isTrue);
  });

  test('open closes a handle that comes too late', () async {
    final hold = host.holdOpen = Completer<void>();
    await expectLater(
      SftpVideoStream.open(
        sftp: host,
        remotePath: _path,
        localFile: File('${folder.path}/late.mp4'),
        maxBytes: video.length,
        stallTimeout: const Duration(milliseconds: 50),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(host.closedFiles, 0);
    hold.complete();
    await _until(() => host.closedFiles == 1);
  });

  test('open leaves nothing behind when it fails', () async {
    for (final (size, matcher) in [
      (0, isA<SftpError>()),
      (11, isA<RemoteFileDownloadLimitException>()),
    ]) {
      const path = '/home/demo/other.mp4';
      host.writeFile(path, Uint8List(size));
      final file = File('${folder.path}/refused.mp4');
      final open = SftpVideoStream.open(
        sftp: host,
        remotePath: path,
        localFile: file,
        maxBytes: 10,
      );
      await expectLater(open, throwsA(matcher));
      expect(file.existsSync(), isFalse);
    }
    expect(host.closedFiles, 2);
  });
}
