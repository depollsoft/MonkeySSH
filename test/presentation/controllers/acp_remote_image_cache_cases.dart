// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/controllers/acp_remote_image_cache.dart';

typedef _HostFile = ({Uint8List bytes, int? size, int? modifyTime});

class _Host extends Fake implements SftpClient {
  final Map<String, _HostFile> files = {};
  final List<String> downloads = [];
  int stats = 0;
  bool failReads = false;
  Completer<SftpFileAttrs>? handleStat;
  late _HostHandle handle;

  /// Holds back the downloads started while it is set.
  Completer<void>? gate;

  void write(String path, int length, {int fill = 1, int modifyTime = 100}) {
    files[path] = (
      bytes: Uint8List(length)..fillRange(0, length, fill),
      size: length,
      modifyTime: modifyTime,
    );
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    stats++;
    final file = files[path];
    if (file == null) throw StateError('No such file');
    return SftpFileAttrs(
      size: file.size,
      modifyTime: file.modifyTime,
      accessTime: file.modifyTime,
    );
  }

  @override
  Future<SftpFile> open(
    String filename, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    downloads.add(filename);
    return handle = _HostHandle(
      files[filename]!.bytes,
      fail: failReads,
      gate: gate?.future,
      handleStat: handleStat?.future,
    );
  }
}

class _HostHandle extends Fake implements SftpFile {
  _HostHandle(this._bytes, {required this.fail, this.gate, this.handleStat});

  final Uint8List _bytes;
  final bool fail;
  final Future<void>? gate;
  final Future<SftpFileAttrs>? handleStat;
  int reads = 0;
  bool closed = false;

  @override
  Future<SftpFileAttrs> stat() async =>
      handleStat ?? SftpFileAttrs(size: _bytes.length);

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 0,
    int maxPendingRequests = 0,
  }) async* {
    // Like SftpFile.read, look up the size when the caller omits it.
    length ??= (await stat()).size;
    if (length == 0) return;
    reads++;
    await gate;
    for (var at = 0; at < _bytes.length; at += 10) {
      if (fail && at > 0) throw StateError('connection closed');
      final end = at + 10 < _bytes.length ? at + 10 : _bytes.length;
      yield Uint8List.sublistView(_bytes, at, end);
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

/// Registers the remote chat image cache tests.
void registerPresentationControllersAcpRemoteImageCacheTests() {
  group('AcpRemoteImageCache', () {
    late _Host host;
    late AcpRemoteImageCache cache;
    setUp(() {
      host = _Host();
      cache = AcpRemoteImageCache(budgetBytes: 100);
    });
    Future<Uint8List?> read(String path) =>
        cache.read(host, path, maxBytes: 80);

    test('does not open an image after the chat closes during stat', () async {
      host.write('/a', 40);
      final loading = read('/a');
      cache.dispose();
      expect(await loading, isNull);
      expect(await read('/a'), isNull);
      expect(host.stats, 1);
      expect(host.downloads, isEmpty);
    });

    test('closing during handle stat prevents the first read', () async {
      host.write('/a', 40);
      final stat = host.handleStat = Completer<SftpFileAttrs>();
      final loading = read('/a');
      await Future<void>.delayed(Duration.zero);
      expect(host.handle.closed, isFalse);
      cache.dispose();
      stat.complete(SftpFileAttrs(size: 40));
      expect(await loading, isNull);
      expect(host.handle.reads, 0);
      expect(host.handle.closed, isTrue);
    });

    test('a handle reporting zero size can still supply bytes', () async {
      final zero = Completer<SftpFileAttrs>()..complete(SftpFileAttrs(size: 0));
      host
        ..write('/a', 40)
        ..handleStat = zero;
      expect(await read('/a'), hasLength(40));
      expect(host.handle.closed, isTrue);
    });

    test('downloads an unchanged image once', () async {
      host.write('/shot.png', 35);
      final first = await read('/shot.png');
      final second = await read('/shot.png');
      expect(first, host.files['/shot.png']!.bytes);
      expect(second, first);
      expect(host.downloads, ['/shot.png']);
      expect(host.stats, 2);
    });

    test('downloads a rewritten image again', () async {
      host.write('/shot.png', 35);
      await read('/shot.png');
      host.write('/shot.png', 35, fill: 2, modifyTime: 101);
      expect((await read('/shot.png'))!.first, 2);
      host.write('/shot.png', 36, fill: 3, modifyTime: 101);
      expect((await read('/shot.png'))!.first, 3);
      expect(host.downloads, hasLength(3));
    });

    test('does not show an image that was deleted', () async {
      host.write('/shot.png', 35);
      await read('/shot.png');
      host.files.clear();
      expect(await read('/shot.png'), isNull);
    });

    test('keeps nothing when the host does not report size and time', () async {
      for (final (size, modifyTime) in [(null, 100), (35, null), (34, 100)]) {
        host
          ..write('/shot.png', 35)
          ..downloads.clear();
        final bytes = host.files['/shot.png']!.bytes;
        host.files['/shot.png'] = (
          bytes: bytes,
          size: size,
          modifyTime: modifyTime,
        );
        expect(await read('/shot.png'), bytes);
        expect(await read('/shot.png'), bytes);
        expect(host.downloads, hasLength(2), reason: '$size $modifyTime');
      }
    });

    test('does not keep an empty file', () async {
      host.write('/empty.png', 0);
      expect(await read('/empty.png'), isEmpty);
      expect(await read('/empty.png'), isEmpty);
      expect(host.downloads, hasLength(2));
    });

    test('refuses an oversized file, declared or not', () async {
      host.write('/big.png', 81);
      expect(await read('/big.png'), isNull);
      expect(host.downloads, isEmpty);
      host.files['/big.png'] = (
        bytes: Uint8List(81),
        size: null,
        modifyTime: 100,
      );
      expect(await read('/big.png'), isNull);
    });

    test('keeps nothing from a download that broke off', () async {
      host
        ..write('/shot.png', 35)
        ..failReads = true;
      expect(await read('/shot.png'), isNull);
      host.failReads = false;
      expect(await read('/shot.png'), hasLength(35));
      expect(host.downloads, hasLength(2));
    });

    test('loads that share a failed download can try again', () async {
      host
        ..write('/a', 40)
        ..failReads = true;
      expect(await Future.wait([read('/a'), read('/a')]), [null, null]);
      host.failReads = false;
      expect(await read('/a'), hasLength(40));
      expect(host.downloads, hasLength(2));
    });

    test('a file rewritten during a download is loaded on its own', () async {
      final gate = host.gate = Completer<void>();
      host.write('/a', 40);
      final older = read('/a');
      await pumpEventQueue();
      expect(host.downloads, hasLength(1));
      host
        ..gate = null
        ..write('/a', 40, fill: 2, modifyTime: 101);
      expect((await read('/a'))!.first, 2);
      // The older download ends last and must not replace the newer image.
      gate.complete();
      expect((await older)!.first, 1);
      expect((await read('/a'))!.first, 2);
      expect(host.downloads, hasLength(2));
    });

    test('drops the least recently used images over the budget', () async {
      for (final name in ['/a', '/b', '/c']) {
        host.write(name, 40);
      }
      await read('/a');
      await read('/b');
      await read('/a');
      await read('/c');
      host.downloads.clear();
      await read('/a');
      await read('/c');
      expect(host.downloads, isEmpty);
      await read('/b');
      expect(host.downloads, ['/b']);
    });

    test('loads of one image at the same time share a download', () async {
      host
        ..write('/a', 40)
        ..write('/b', 40);
      final loads = await Future.wait([read('/a'), read('/a'), read('/a')]);
      expect(loads, everyElement(hasLength(40)));
      expect(host.downloads, ['/a']);
      await read('/b');
      host.downloads.clear();
      await read('/a');
      await read('/b');
      expect(host.downloads, isEmpty);
    });
  });
}
