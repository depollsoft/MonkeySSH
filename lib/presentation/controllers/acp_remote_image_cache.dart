/// Reads the images of an agent chat from the host over SFTP, and keeps the
/// most recent ones.
library;

import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// A download that every load of the same version of a file waits for.
typedef _Download = ({
  SftpClient sftp,
  int? size,
  int? modifyTime,
  Future<Uint8List?> bytes,
});

typedef _CachedImage = ({Uint8List bytes, int modifyTime});

/// Keeps the bytes of recently shown remote images.
///
/// A chat loads the same image again when it is opened full screen and each
/// time it scrolls back into view. Every read first asks the host for the
/// file's size and modification time, so an image the agent has rewritten is
/// downloaded again, and one that has not changed costs a single round trip.
class AcpRemoteImageCache {
  /// Creates a cache that holds up to [budgetBytes] of image files.
  AcpRemoteImageCache({this.budgetBytes = 16 * 1024 * 1024});

  /// The most bytes kept in total.
  final int budgetBytes;

  // Ordered from the least to the most recently used.
  final _images = <String, _CachedImage>{};
  var _retainedBytes = 0;
  final _downloads = <String, _Download>{};

  var _disposed = false;

  /// Stops loading images once the chat and its viewer have closed.
  /// Requests already sent to the host can still finish.
  void dispose() {
    _disposed = true;
    _downloads.clear();
    _images.clear();
    _retainedBytes = 0;
  }

  /// The bytes of the file at [path], or null when it cannot be read or holds
  /// more than [maxBytes].
  Future<Uint8List?> read(
    SftpClient sftp,
    String path, {
    required int maxBytes,
  }) async {
    if (_disposed) return null;
    try {
      final stat = await sftp.stat(path);
      if (_disposed) return null;
      final size = stat.size;
      if (size != null && size > maxBytes) return null;

      final cached = _remove(path);
      if (cached != null &&
          cached.bytes.length == size &&
          cached.modifyTime == stat.modifyTime) {
        _add(path, cached);
        return cached.bytes;
      }

      final running = _downloads[path];
      if (running != null &&
          identical(running.sftp, sftp) &&
          running.size == size &&
          running.modifyTime == stat.modifyTime) {
        return await running.bytes;
      }

      final download = (
        sftp: sftp,
        size: size,
        modifyTime: stat.modifyTime,
        bytes: _download(sftp, path, maxBytes),
      );
      _downloads[path] = download;
      final Uint8List? bytes;
      // Another load may find a newer version and replace this download.
      var latest = false;
      try {
        bytes = await download.bytes;
      } finally {
        latest = identical(_downloads[path]?.bytes, download.bytes);
        if (latest) _downloads.remove(path);
      }
      if (_disposed) return null;
      final modifyTime = stat.modifyTime;
      // A length other than the one just reported means that the file changed
      // while it was read.
      if (latest &&
          bytes != null &&
          modifyTime != null &&
          bytes.length == size) {
        _add(path, (bytes: bytes, modifyTime: modifyTime));
      }
      return bytes;
    } on Object {
      return null;
    }
  }

  Future<Uint8List?> _download(
    SftpClient sftp,
    String path,
    int maxBytes,
  ) async {
    final file = await sftp.open(path);
    final builder = BytesBuilder(copy: false);
    try {
      if (_disposed) return null;
      // Do the handle lookup that read() would otherwise do internally.
      // The chat can close while it is pending, before any reads are queued.
      final size = (await file.stat()).size;
      if (_disposed || size == null || size > maxBytes) return null;
      // As in SftpFile.read, a reported zero may be a virtual file. Read
      // sequentially to EOF, stopping at the first byte beyond the limit.
      final chunks = size == 0
          ? file.read(length: maxBytes + 1, maxPendingRequests: 1)
          : file.read(length: size);
      await for (final chunk in chunks) {
        if (_disposed) return null;
        builder.add(chunk);
        // The reported size can be missing or wrong.
        if (builder.length > maxBytes) return null;
      }
    } finally {
      await file.close();
    }
    return _disposed ? null : builder.takeBytes();
  }

  void _add(String path, _CachedImage image) {
    // Empty files would add entries that the budget never drops.
    if (image.bytes.isEmpty || image.bytes.length > budgetBytes) return;
    _remove(path);
    _images[path] = image;
    _retainedBytes += image.bytes.length;
    while (_retainedBytes > budgetBytes) {
      _remove(_images.keys.first);
    }
  }

  _CachedImage? _remove(String path) {
    final image = _images.remove(path);
    if (image != null) _retainedBytes -= image.bytes.length;
    return image;
  }
}
